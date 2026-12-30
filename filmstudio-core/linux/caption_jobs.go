package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"strings"
	"time"
)

func (s session) translate(ctx context.Context, f *filmDocument, item *footage, p params, key string) (object, error) {
	lang := strings.TrimSpace(get(p, "language", ""))
	if lang == "" {
		return nil, invalid("Expected a target language")
	}
	selected := map[string]bool{}
	if raw, ok := p["segmentIDs"]; ok {
		var ids []string
		if json.Unmarshal(raw, &ids) != nil {
			return nil, invalid("Invalid segmentIDs")
		}
		for _, id := range ids {
			selected[strings.ToUpper(id)] = true
		}
	}
	var pending []*cue
	for i := range item.Cues {
		c := &item.Cues[i]
		if c.Text == "" || p["segmentIDs"] != nil && !selected[c.ID] {
			continue
		}
		if _, ok := c.Translations[lang]; !ok || get(p, "overwrite", false) {
			pending = append(pending, c)
		}
	}
	if len(pending) == 0 {
		return object{"translated": 0}, nil
	}
	model, err := s.model(ctx, "chat", get(p, "model", s.models["translation"]))
	if err != nil {
		return nil, err
	}
	for start := 0; start < len(pending); start += 30 {
		batch := pending[start:min(start+30, len(pending))]
		var lines []string
		for _, c := range batch {
			lines = append(lines, c.Text)
		}
		prompt, _ := json.Marshal(lines)
		body := object{"model": model["id"], "stream": false, "messages": []object{
			{"role": "system", "content": "Translate each caption into " + lang + ". Return a JSON array of strings in the same order. Preserve placeholders."},
			{"role": "user", "content": string(prompt)}}}
		data, err := s.request(ctx, "chat/completions", body, "translate:"+key+":"+batch[0].ID)
		if err != nil {
			return nil, err
		}
		var response struct {
			Choices []struct{ Message struct{ Content string } }
		}
		var translated []string
		if json.Unmarshal(data, &response) != nil || len(response.Choices) == 0 || json.Unmarshal([]byte(response.Choices[0].Message.Content), &translated) != nil || len(translated) != len(batch) {
			return nil, fmt.Errorf("Incomplete translation")
		}
		for i, c := range batch {
			if c.Translations == nil {
				c.Translations = map[string]string{}
			}
			c.Translations[lang] = translated[i]
		}
		if err := f.commit(); err != nil {
			return nil, err
		}
	}
	return object{"language": lang, "translated": len(pending)}, nil
}

func (s session) transcribe(ctx context.Context, f *filmDocument, item *footage, p params, key string) (object, error) {
	path, err := item.mediaPath()
	if err != nil {
		return nil, invalid("Create caption footage with --path first")
	}
	if p["fallbackModel"] != nil || p["fallbackProvider"] != nil || p["minConfidence"] != nil || p["maxRunes"] != nil {
		return nil, invalid("Use --apple-host for timing fallback and cue segmentation controls")
	}
	provider := strings.ToLower(get(p, "provider", "openai"))
	data, err := s.request(ctx, "transcriptions/models", nil, "")
	if err != nil {
		return nil, err
	}
	var catalog struct {
		Models []struct {
			ModelID, Provider string
			MaxBytes          int64
			Prompt            bool
		}
	}
	if json.Unmarshal(data, &catalog) != nil {
		return nil, fmt.Errorf("Invalid transcription model list")
	}
	model := get(p, "model", s.models["transcription"])
	var maxBytes int64
	var prompt bool
	for _, m := range catalog.Models {
		if m.Provider == provider && (model == "" || m.ModelID == model) {
			model, maxBytes, prompt = m.ModelID, m.MaxBytes, m.Prompt
			break
		}
	}
	if model == "" || maxBytes <= 0 {
		return nil, invalid("Unavailable transcription model")
	}
	// Extract just the audio, even when the user selected a video as caption input.
	dir := ".audio-" + newID()
	err = f.root.Mkdir(dir, 0700)
	if err != nil {
		return nil, err
	}
	defer f.root.RemoveAll(dir)
	audio := filepath.Join(f.path, dir, "caption.m4a")
	if _, err := ffCommand(ctx, "ffmpeg", "-nostdin", "-v", "error", "-protocol_whitelist", "file", "-format_whitelist", mediaFormats, "-i", filepath.Join(f.path, path), "-vn", "-ac", "1", "-ar", "16000", "-c:a", "aac", audio); err != nil {
		return nil, err
	}
	file, err := f.root.Open(filepath.Join(dir, "caption.m4a"))
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || info.Size() <= 0 || info.Size() > maxBytes {
		return nil, invalid("Audio exceeds the selected transcription model's size limit")
	}
	data, err = s.request(ctx, "transcriptions/uploads", object{"filename": "caption.m4a", "sizeBytes": info.Size(), "contentType": "audio/mp4"}, "")
	if err != nil {
		return nil, err
	}
	var auth struct {
		UploadURL, ObjectKey string
		Headers              map[string]string
	}
	if json.Unmarshal(data, &auth) != nil || auth.ObjectKey == "" {
		return nil, fmt.Errorf("Missing upload authorization")
	}
	response, err := s.transfer(ctx, http.MethodPut, auth.UploadURL, file, info.Size(), auth.Headers)
	if err != nil {
		return nil, err
	}
	response.Body.Close()
	body := object{"filename": "caption.m4a", "objectKey": auth.ObjectKey, "model": model, "diarization": false}
	if language := get(p, "language", ""); language != "" {
		body["language"] = language
	}
	if hint := get(p, "termsHint", ""); prompt && hint != "" {
		body["prompt"] = hint
	}
	data, err = s.request(ctx, "transcriptions", body, "transcribe:"+key+":"+provider+":0")
	if err != nil {
		return nil, err
	}
	var receipt struct{ Key string }
	if json.Unmarshal(data, &receipt) != nil || !jobPattern.MatchString(receipt.Key) {
		return nil, fmt.Errorf("Invalid transcription handle")
	}
	for {
		data, err = s.request(ctx, "transcriptions/"+receipt.Key, nil, "")
		if err != nil {
			return nil, err
		}
		var job struct {
			Status   string
			Segments []cue
		}
		if json.Unmarshal(data, &job) != nil {
			return nil, fmt.Errorf("Invalid transcription response")
		}
		switch job.Status {
		case "queued", "processing":
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(2 * time.Second):
			}
		case "succeeded":
			if len(job.Segments) == 0 {
				return nil, fmt.Errorf("No speech found")
			}
			for i, c := range job.Segments {
				if c.Start < 0 || c.End <= c.Start || c.End > 86400000 {
					return nil, invalid("Invalid caption timing")
				}
				job.Segments[i].ID = newID()
				item.Duration = max(item.Duration, float64(c.End)/1000)
			}
			item.Cues = job.Segments
			item.CaptionVersion = newID()
			return object{"versionID": item.CaptionVersion, "segmentCount": len(item.Cues)}, f.commit()
		default:
			return nil, fmt.Errorf("Transcription failed")
		}
	}
}
