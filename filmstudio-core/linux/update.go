package main

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Set by package-linux-cli.sh from the same SUPublicEDKey as the Mac CLI.
var updatePublicKey string

const releasesURL = "https://github.com/rxtech-lab/film-workflow/releases/"
const maxArchive = 256 << 20

type release struct {
	Archive string
	Version string
	SHA256  string
}

func releaseName() string {
	arch := runtime.GOARCH
	if arch == "arm" {
		arch = "armv7"
	}
	return "filmstudio-core-linux-" + arch
}

func versionParts(v string) ([]uint64, error) {
	parts := strings.Split(v, ".")
	if len(parts) != 3 {
		return nil, errors.New("Invalid release version")
	}
	var numbers []uint64
	for _, part := range parts {
		n, err := strconv.ParseUint(part, 10, 32)
		if err != nil || strconv.FormatUint(n, 10) != part {
			return nil, errors.New("Invalid release version")
		}
		numbers = append(numbers, n)
	}
	return numbers, nil
}

func verifyRelease(data []byte, key string, installed string) (release, bool, error) {
	var envelope struct{ Payload, Signature []byte }
	var r release
	pub, err := base64.StdEncoding.DecodeString(key)
	if err != nil || len(pub) != ed25519.PublicKeySize || json.Unmarshal(data, &envelope) != nil ||
		!ed25519.Verify(pub, envelope.Payload, envelope.Signature) {
		return r, false, errors.New("Invalid CLI release signature")
	}
	if json.Unmarshal(envelope.Payload, &r) != nil || r.Archive != releaseName()+".tar.gz" {
		return r, false, errors.New("Wrong CLI release target")
	}
	if hash, err := hex.DecodeString(r.SHA256); err != nil || len(hash) != sha256.Size {
		return r, false, errors.New("Invalid CLI archive digest")
	}
	current, err := versionParts(installed)
	if err != nil {
		return r, false, err
	}
	next, err := versionParts(r.Version)
	return r, err == nil && slices.Compare(next, current) > 0, err
}

func download(ctx context.Context, path string, output io.Writer, limit int64) error {
	client := http.Client{Timeout: 5 * time.Minute, CheckRedirect: func(r *http.Request, via []*http.Request) error {
		if r.URL.Scheme != "https" || len(via) > 5 {
			return errors.New("Invalid release redirect")
		}
		return nil
	}}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, releasesURL+path, nil)
	if err != nil {
		return err
	}
	resp, err := client.Do(request)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("CLI release unavailable (HTTP %d)", resp.StatusCode)
	}
	n, err := io.Copy(output, io.LimitReader(resp.Body, limit+1))
	if n > limit {
		return errors.New("Release asset exceeds size limit")
	}
	return err
}

// Unpack only a verified digest into a new, private root. Reject links,
// devices, duplicate files, parent traversal and unexpectedly large archives.
func unpackRelease(root *os.Root, file *os.File, r release) error {
	sum := sha256.New()
	n, err := io.Copy(sum, io.LimitReader(file, maxArchive+1))
	if err != nil || n > maxArchive || hex.EncodeToString(sum.Sum(nil)) != r.SHA256 {
		return errors.New("CLI archive digest mismatch")
	}
	if _, err = file.Seek(0, io.SeekStart); err != nil {
		return err
	}
	gz, err := gzip.NewReader(file)
	if err != nil {
		return err
	}
	defer gz.Close()
	stream := io.LimitedReader{R: gz, N: 1 << 30}
	reader := tar.NewReader(&stream)
	for count := 0; ; count++ {
		header, err := reader.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		name := strings.TrimSuffix(header.Name, "/")
		if count > 50000 || !filepath.IsLocal(name) || filepath.Clean(name) != name || (name != "filmstudio-core" && name != "MotionSwift" && !strings.HasPrefix(name, "MotionSwift/")) {
			return errors.New("Invalid CLI archive path")
		}
		switch header.Typeflag {
		case tar.TypeDir:
			if err = root.MkdirAll(name, 0755); err != nil {
				return err
			}
		case tar.TypeReg:
			mode := os.FileMode(0644)
			if header.Mode&0111 != 0 {
				mode = 0755
			}
			dest, err := root.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, mode)
			if err != nil {
				return err
			}
			_, err = io.Copy(dest, reader)
			if err = errors.Join(err, dest.Close()); err != nil {
				return err
			}
		default:
			return errors.New("Unsupported CLI archive entry")
		}
	}
	if _, err = io.Copy(io.Discard, &stream); err != nil {
		return err
	}
	if stream.N == 0 {
		return errors.New("CLI archive expansion limit exceeded")
	}
	tools := []string{"filmstudio-core"}
	if runtime.GOARCH == "amd64" || runtime.GOARCH == "arm64" {
		tools = append(tools, "MotionSwift/payload/motionswift", "MotionSwift/payload/helpers/ffmpeg", "MotionSwift/payload/helpers/ffprobe")
	}
	for _, name := range tools {
		info, err := root.Stat(name)
		if err != nil || !info.Mode().IsRegular() || info.Mode()&0100 == 0 {
			return fmt.Errorf("Missing release executable %s", name)
		}
	}
	return nil
}

// Lock the actual executable inode, including when the caller used a symlink.
// Running sessions retain their old runtime even after a later upgrade.
func lease(path string, mode int) (*os.File, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	if err = syscall.Flock(int(f.Fd()), mode|syscall.LOCK_NB); err != nil {
		f.Close()
		return nil, fmt.Errorf("CLI installation busy: %w", err)
	}
	return f, nil
}

func launcherPath() (string, string, error) {
	name, err := exec.LookPath(os.Args[0])
	if err != nil {
		return "", "", err
	}
	link, err := filepath.Abs(name)
	if err != nil {
		return "", "", err
	}
	running, err := os.Executable()
	if err != nil {
		return "", "", err
	}
	running, err = filepath.EvalSymlinks(running)
	if err != nil {
		return "", "", err
	}
	return link, running, checkLauncher(link, running)
}

func checkLauncher(link, current string) error {
	entry, err := os.Lstat(link)
	if err != nil || entry.Mode()&os.ModeSymlink == 0 || entry.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) {
		return errors.New("Update through a user-owned launcher symlink to filmstudio-core")
	}
	if target, err := filepath.EvalSymlinks(link); err != nil || target != current {
		return errors.New("CLI launcher changed during update")
	}
	return nil
}

func probeVersion(ctx context.Context, executable string) *exec.Cmd {
	return exec.CommandContext(ctx, executable, "--version")
}

func installRelease(ctx context.Context, link, current string, archive *os.File, r release,
	probe func(context.Context, string) *exec.Cmd) error {
	if err := checkLauncher(link, current); err != nil {
		return err
	}
	stage, err := os.MkdirTemp(filepath.Dir(filepath.Dir(current)), "filmstudio-core."+r.Version+".")
	if err != nil {
		return err
	}
	installed := false
	defer func() {
		if !installed {
			os.RemoveAll(stage)
		}
	}()
	root, err := os.OpenRoot(stage)
	if err != nil {
		return err
	}
	defer root.Close()
	if err = unpackRelease(root, archive, r); err != nil {
		return err
	}
	candidate := filepath.Join(stage, "filmstudio-core")
	check, stop := context.WithTimeout(ctx, 15*time.Second)
	defer stop()
	cmd := probe(check, candidate)
	cmd.Env = []string{}
	data, err := cmd.Output()
	var result struct{ CoreVersion, Architecture, Platform string }
	if err != nil {
		return fmt.Errorf("Cannot run staged CLI: %w", err)
	}
	if json.Unmarshal(data, &result) != nil || result.CoreVersion != r.Version || result.Platform != "linux" || result.Architecture != runtime.GOARCH {
		return errors.New("CLI version or architecture mismatch")
	}
	lock, err := lease(current, syscall.LOCK_EX)
	if err != nil {
		return err
	}
	defer lock.Close()
	tmp := filepath.Join(filepath.Dir(link), ".filmstudio-"+newID())
	if err = os.Symlink(candidate, tmp); err != nil {
		return err
	}
	defer os.Remove(tmp)
	if err = checkLauncher(link, current); err != nil {
		return err
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	if err = os.Rename(tmp, link); err != nil {
		return err
	}
	installed = true
	return nil
}

const updateSettings = "updates.json"

type updatePreferences struct {
	Automatic bool  `json:"automatic"`
	LastCheck int64 `json:"lastCheck"`
}

func readPreferences(root *os.Root) (updatePreferences, error) {
	var prefs updatePreferences
	err := readJSON(root, updateSettings, &prefs)
	if errors.Is(err, os.ErrNotExist) {
		err = nil
	}
	return prefs, err
}

func scheduleIfDue(ctx context.Context) {
	config, err := os.UserConfigDir()
	if err != nil {
		return
	}
	if _, err := os.Lstat(filepath.Join(config, "filmstudio-core", updateSettings)); err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 200*time.Millisecond)
	defer cancel()
	_ = withConfig(ctx, func(root *os.Root) error {
		prefs, err := readPreferences(root)
		now := time.Now().Unix()
		if err != nil || !prefs.Automatic || now-prefs.LastCheck < 86400 {
			return err
		}
		link, _, err := launcherPath()
		if err != nil {
			return err
		}
		worker := exec.Command(link, "update")
		worker.Dir = "/"
		worker.Env = []string{"HOME=" + os.Getenv("HOME"), "XDG_CONFIG_HOME=" + config}
		if err := worker.Start(); err != nil {
			return err
		}
		worker.Process.Release()
		prefs.LastCheck = now
		return writeAtomic(root, updateSettings, prefs)
	})
}

func updateCLI(ctx context.Context, name string, flags map[string]string) (object, error) {
	auto, setting := flags["auto"]
	check := name == "check-update" || flags["check"] == "true"
	if (name == "check-update" && len(flags) > 0) || len(flags) > 1 || (setting && auto != "on" && auto != "off") || (!setting && !check && len(flags) > 0) {
		return nil, invalid("Use check-update, update, update --check or update --auto on|off")
	}
	result := object{"coreVersion": coreVersion, "managedBy": "filmstudio-core"}
	err := withConfig(ctx, func(root *os.Root) error {
		if setting {
			result["automatic"] = auto == "on"
			return writeAtomic(root, updateSettings, updatePreferences{Automatic: auto == "on"})
		}
		prefs, err := readPreferences(root)
		result["automatic"] = prefs.Automatic
		return err
	})
	if err != nil || setting {
		return result, err
	}
	var manifest strings.Builder
	if err := download(ctx, "latest/download/"+releaseName()+".json", &manifest, 16<<10); err != nil {
		return nil, err
	}
	r, newer, err := verifyRelease([]byte(manifest.String()), updatePublicKey, coreVersion)
	if err != nil {
		return nil, err
	}
	result["latestVersion"], result["updateAvailable"] = r.Version, newer
	if check || !newer {
		return result, nil
	}
	link, current, err := launcherPath()
	if err != nil {
		return nil, err
	}
	archive, err := os.CreateTemp("", "filmstudio-*.tar.gz")
	if err != nil {
		return nil, err
	}
	defer os.Remove(archive.Name())
	defer archive.Close()
	if err := download(ctx, "download/v"+r.Version+"/"+r.Archive, archive, maxArchive); err != nil {
		return nil, err
	}
	if _, err := archive.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	if err := installRelease(ctx, link, current, archive, r, probeVersion); err != nil {
		return nil, err
	}
	result["updated"], result["updateAvailable"], result["coreVersion"] = true, false, r.Version
	return result, nil
}
