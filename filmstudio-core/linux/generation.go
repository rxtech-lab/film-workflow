package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

// Receipts and takes share a Portable.json commit. Never store credentials,
// signed result URLs or provider response bodies in the library.
type receipt struct {
	FootageID string `json:"footageID"`
	TakeID    string `json:"takeID"`
	Model     string `json:"model"`
	Prompt    string `json:"prompt"`
	Language  string `json:"language"`
	JobID     string `json:"jobID,omitempty"`
	Complete  bool   `json:"complete,omitempty"`
	Failed    bool   `json:"failed,omitempty"`
}

var keyPattern = regexp.MustCompile(`^[!-~]{1,200}$`)
var jobPattern = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,256}$`)

func (s session) model(ctx context.Context, capability, preferred string) (object, error) {
	if preferred == "" {
		preferred = s.models[capability]
	}
	if preferred == "" {
		preferred = os.Getenv("FILMSTUDIO_" + strings.ToUpper(capability) + "_MODEL")
	}
	result, err := s.listFlowcyModels(ctx, params{})
	if err != nil {
		return nil, err
	}
	var choice object
	for _, row := range result["models"].([]object) {
		if capability == "speech" && row["provider"] != "gemini" {
			continue
		}
		if row["capability"] != capability || preferred != "" && preferred != row["id"] {
			continue
		}
		if choice == nil || row["isDefault"] == true {
			choice = row
		}
		if row["isDefault"] == true {
			break
		}
	}
	if choice == nil {
		return nil, invalid("Unknown Flowcy model for " + capability)
	}
	return choice, nil
}

func priceFor(item *footage, model object) (int64, error) {
	price, ok := model["estimate"].(object)
	if !ok {
		return 0, fmt.Errorf("Price unavailable")
	}
	unit, _ := price["unit"].(string)
	per, valid := price["pointsPerUnit"].(int64)
	var count int64
	switch strings.ToLower(unit) {
	case "request", "call", "generation":
		count = 1
	case "video", "image":
		if unit == item.Kind {
			count = 1
		}
	case "track":
		if item.Kind == "music" {
			count = 1
		}
	case "seconds", "second":
		if item.Kind == "video" {
			count = 8
		}
	case "character", "characters":
		if item.Kind == "narration" {
			count = int64(utf8.RuneCountInString(item.Prompt))
		}
	case "1k_characters", "1000_characters":
		if item.Kind == "narration" {
			count = int64(utf8.RuneCountInString(item.Prompt)+999) / 1000
		}
	}
	if !valid || count <= 0 || per < 0 || per > math.MaxInt64/count {
		return 0, fmt.Errorf("Price unavailable for %s", unit)
	}
	return count * per, nil
}

func (s session) reserve(key string, credits int64, limit int64) error {
	if s.limit != nil {
		limit = min(limit, *s.limit)
	}
	available := limit
	for other, n := range s.reserved {
		if other != key {
			available = max(0, available-n)
		}
	}
	if credits > available {
		return &rpcError{Code: -32011, Message: "billing.required", Data: object{"reason": "maxCredits", "requiredCredits": credits, "availableCredits": available, "shortfall": credits - available}}
	}
	s.reserved[key] = credits
	return nil
}

func (s session) job(ctx context.Context, f *filmDocument, name string, p params) (object, error) {
	item := f.library.Footage[strings.ToUpper(get(p, "footageID", ""))]
	if item == nil {
		return nil, invalid("Unknown footageID")
	}
	if strings.HasPrefix(name, "caption.") {
		if item.Kind != "caption" {
			return nil, invalid("Expected caption footage")
		}
		key := get(p, "idempotencyKey", newID())
		if !keyPattern.MatchString(key) || len(key) > 128 {
			return nil, invalid("Invalid caption idempotencyKey")
		}
		if name == "caption.translate" {
			return s.translate(ctx, f, item, p, key)
		}
		return s.transcribe(ctx, f, item, p, key)
	}
	key := get(p, "idempotencyKey", "")
	pending := ""
	for k, r := range f.library.Jobs {
		if r != nil && r.FootageID == item.ID && r.JobID != "" && !r.Complete && !r.Failed {
			pending = k
			break
		}
	}
	if name == "generate.status" {
		out := object{"running": false, "pendingJobID": nil, "provider": nil}
		if pending != "" {
			out["pendingJobID"] = f.library.Jobs[pending].JobID
			out["provider"] = "flowcy"
		}
		return out, nil
	}
	if name == "generate.resume" {
		if pending == "" || key != "" && key != pending {
			return nil, invalid("No matching pending job")
		}
		key = pending
	} else if name != "generate."+item.Kind {
		return nil, invalid("Mismatched footage kind")
	}
	if get(p, "restartLocal", false) {
		return nil, invalid("Local MLX generation requires --apple-host")
	}
	estimate := get(p, "estimate", false)
	if !estimate && !keyPattern.MatchString(key) {
		return nil, invalid("Provide a printable idempotencyKey up to 200 bytes")
	}
	if !estimate && pending != "" && pending != key {
		return nil, invalid("Resume the pending job first")
	}
	limit := get(p, "maxCredits", int64(math.MaxInt64))
	if limit < 0 {
		return nil, invalid("Negative maxCredits")
	}
	prior := f.library.Jobs[key]
	preferred := get(p, "model", "")
	lang := get(p, "language", "")
	if prior != nil {
		if item.ID != prior.FootageID || !uuidPattern.MatchString(prior.TakeID) || preferred != "" && preferred != prior.Model || p["language"] != nil && lang != prior.Language {
			return nil, invalid("idempotencyKey reused")
		}
		preferred = prior.Model
		if !estimate && prior.Complete {
			return takeResult(item, prior, true), nil
		}
		if !estimate && prior.Failed {
			return nil, fmt.Errorf("Generation previously failed")
		}
	}
	capability := item.Kind
	if capability == "narration" {
		capability = "speech"
	}
	if prior == nil || prior.JobID == "" {
		if strings.TrimSpace(item.Prompt) == "" && !estimate {
			return nil, invalid("Provide a prompt")
		}
		model, err := s.model(ctx, capability, preferred)
		if err != nil {
			return nil, err
		}
		preferred = model["id"].(string)
		if capability == "speech" && model["provider"] != "gemini" {
			return nil, invalid("Use --apple-host for this speech provider")
		}
		credits, priceErr := priceFor(item, model)
		if priceErr != nil && (estimate || s.limit != nil || p["maxCredits"] != nil) {
			return nil, priceErr
		}
		if estimate {
			return object{"model": preferred, "credits": credits, "submitted": false}, nil
		}
		if prior != nil && item.Prompt != prior.Prompt {
			return nil, invalid("Prompt changed for this key")
		}
		if err := s.reserve(key, credits, limit); err != nil {
			return nil, err
		}
		if prior == nil {
			prior = &receipt{FootageID: item.ID, TakeID: newID(), Prompt: item.Prompt, Model: preferred, Language: lang}
			if f.library.Jobs == nil {
				f.library.Jobs = map[string]*receipt{}
			}
			f.library.Jobs[key] = prior
			if err := f.commit(); err != nil {
				delete(s.reserved, key)
				return nil, err
			}
		}
	} else if estimate {
		return object{"model": preferred, "credits": 0, "submitted": false}, nil
	}
	last := -1.0
	progress := func(n float64) {
		if n > last {
			last = n
			s.notify("job.progress", object{"footageID": item.ID, "method": name, "fraction": n})
		}
	}
	progress(0)
	if err := s.generate(ctx, f, item, prior, key, progress); err != nil {
		return nil, err
	}
	progress(1)
	return takeResult(item, prior, false), nil
}

func takeResult(item *footage, r *receipt, reused bool) object {
	return object{"footageID": item.ID, "takeID": r.TakeID, "sourceID": item.Kind + ":" + r.TakeID, "reused": reused}
}

func (s session) generate(ctx context.Context, f *filmDocument, item *footage, r *receipt, key string, progress func(float64)) error {
	var result struct {
		JobID  string `json:"job_id"`
		Audio  string `json:"audio_base64"`
		Mime   string `json:"mime_type"`
		Images []struct {
			Mime string `json:"mime_type"`
			Data string `json:"b64_json"`
		} `json:"images"`
	}
	if r.JobID == "" {
		body := object{"model": r.Model, "prompt": r.Prompt}
		route := ""
		switch item.Kind {
		case "image":
			route = "images"
			body["n"] = 1
		case "video":
			route = "videos"
			body["duration_seconds"] = 8
			body["aspect_ratio"] = "16:9"
		case "music":
			route = "music"
			body["images"] = []object{}
		case "narration":
			route = "speech"
			body = object{"provider": "gemini", "transcript": r.Prompt, "speakers": []object{{"name": "Narrator", "voice": "Kore"}}}
		default:
			return invalid("Invalid generation kind")
		}
		data, err := s.request(ctx, "ai/"+route, body, key)
		if err != nil {
			return err
		}
		if json.Unmarshal(data, &result) != nil {
			return fmt.Errorf("Invalid generation response")
		}
		if item.Kind == "music" || item.Kind == "video" {
			if !jobPattern.MatchString(result.JobID) {
				return fmt.Errorf("Invalid Flowcy job ID")
			}
			r.JobID = result.JobID
			if err := f.commit(); err != nil {
				return err
			}
		}
	}
	if r.JobID != "" {
		if !jobPattern.MatchString(r.JobID) {
			return invalid("Invalid stored job ID")
		}
		for {
			data, err := s.request(ctx, "jobs/"+r.JobID, nil, "")
			if err != nil {
				return err
			}
			var job struct {
				Status  string
				Percent int    `json:"progress_percent"`
				URL     string `json:"result_url"`
				Meta    struct {
					Mime string `json:"mime_type"`
				} `json:"result_meta"`
			}
			if json.Unmarshal(data, &job) != nil {
				return fmt.Errorf("Invalid job response")
			}
			switch job.Status {
			case "queued", "processing":
				progress(float64(min(max(job.Percent, 0), 99)) / 100)
				select {
				case <-ctx.Done():
					return ctx.Err()
				case <-time.After(2 * time.Second):
				}
			case "failed", "cancelled", "canceled":
				r.Failed = true
				if err := f.commit(); err != nil {
					return err
				}
				return fmt.Errorf("Generation failed")
			case "succeeded":
				response, err := s.transfer(ctx, http.MethodGet, job.URL, nil, 0, nil)
				if err != nil {
					return err
				}
				defer response.Body.Close()
				return f.acceptTake(ctx, item, r, job.Meta.Mime, response.Body)
			default:
				return fmt.Errorf("Unexpected generation status")
			}
		}
	}
	encoded, mime := result.Audio, result.Mime
	if item.Kind == "image" && len(result.Images) > 0 {
		encoded, mime = result.Images[0].Data, result.Images[0].Mime
	}
	data, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(data) == 0 {
		return fmt.Errorf("Missing generated media")
	}
	return f.acceptTake(ctx, item, r, mime, bytes.NewReader(data))
}

// Storage requests never carry the Flowcy bearer token or follow redirects.
func (s session) transfer(ctx context.Context, method, raw string, body io.Reader, size int64, headers map[string]string) (*http.Response, error) {
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.Host == "" || u.Fragment != "" {
		return nil, invalid("Invalid storage URL")
	}
	if u.Scheme != "https" {
		base, _ := serviceURL(s.endpoint)
		if base == nil || u.Scheme != "http" || base.Scheme != "http" || u.Host != base.Host {
			return nil, invalid("Insecure storage URL")
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, raw, body)
	if err != nil {
		return nil, invalid("Invalid storage request")
	}
	req.ContentLength = size
	for key, value := range headers {
		req.Header.Set(key, value)
	}
	client := *flowcyHTTP
	client.Timeout = 30 * time.Minute
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("Media transfer failed")
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		resp.Body.Close()
		return nil, fmt.Errorf("Media transfer failed: HTTP %d", resp.StatusCode)
	}
	return resp, nil
}

func (f *filmDocument) acceptTake(ctx context.Context, item *footage, r *receipt, mime string, reader io.Reader) error {
	ext := map[string]string{"image/png": ".png", "image/jpeg": ".jpg", "image/webp": ".webp", "audio/wav": ".wav", "audio/x-wav": ".wav", "audio/mpeg": ".mp3", "audio/mp4": ".m4a", "audio/aac": ".aac", "video/mp4": ".mp4", "video/quicktime": ".mov"}[mime]
	if ext == "" {
		return fmt.Errorf("Unsupported result type %s", mime)
	}
	take := &footage{ID: r.TakeID, Kind: item.Kind, Name: item.Name, Extension: ext}
	if err := f.copyMedia(ctx, reader, take); err != nil {
		return err
	}
	r.Complete = true
	item.ActiveTakeID = take.ID
	item.Takes = append(item.Takes, take)
	if err := f.commit(); err != nil {
		path, _ := take.mediaPath()
		_ = f.root.Remove(path)
		return err
	}
	return nil
}
