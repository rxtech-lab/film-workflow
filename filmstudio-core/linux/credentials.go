package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"time"

	"golang.org/x/oauth2"
)

func privateToUser(info os.FileInfo) bool {
	stat, ok := info.Sys().(*syscall.Stat_t)
	return ok && stat.Uid == uint32(os.Geteuid()) && info.Mode().Perm()&0077 == 0
}

// Lock the directory, since writeAtomic replaces the token file's inode.
// Hold the lock across read, exchange, and save: RxAuth rotates refresh tokens.
func (a *standaloneAuth) withStore(ctx context.Context, use func(*os.Root) error) error {
	config, err := os.UserConfigDir()
	if err != nil {
		return err
	}
	dir := filepath.Join(config, "filmstudio-core")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return err
	}
	defer root.Close()
	lock, err := root.Open(".")
	if err != nil {
		return err
	}
	defer lock.Close()
	info, err := lock.Stat()
	if err != nil {
		return err
	}
	entry, err := os.Lstat(dir)
	if err != nil || !os.SameFile(info, entry) || !privateToUser(info) {
		return fmt.Errorf("Expected a private, user-owned credentials directory (0700) at %s", dir)
	}
	for {
		err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return use(root)
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(50 * time.Millisecond):
		}
	}
}

func (a *standaloneAuth) logout(ctx context.Context) error {
	return a.withStore(ctx, func(root *os.Root) error {
		err := root.Remove(a.filename)
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	})
}

func (a *standaloneAuth) load(root *os.Root) (*oauth2.Token, error) {
	file, err := root.OpenFile(a.filename, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if errors.Is(err, os.ErrNotExist) {
		return nil, authRequired(a.base)
	}
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	// os.Root can resolve a relative symlink inside the root. Require the
	// directory entry itself to be the private file opened above.
	entry, err := root.Lstat(a.filename)
	if err != nil || !os.SameFile(info, entry) || !info.Mode().IsRegular() || !privateToUser(info) {
		return nil, errors.New("Expected a private, user-owned credentials file (0600)")
	}
	const limit = 1 << 20
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	var token oauth2.Token
	if err != nil || len(data) > limit || json.Unmarshal(data, &token) != nil {
		return nil, errors.New("Invalid saved credentials. Run filmstudio-core auth login again")
	}
	return &token, nil
}

func (a *standaloneAuth) accessToken(ctx context.Context, rejected string) (string, error) {
	var access string
	err := a.withStore(ctx, func(root *os.Root) error {
		token, err := a.load(root)
		if err != nil {
			return err
		}
		// A concurrent process may already have replaced the rejected token.
		deadline := time.Now()
		if token.RefreshToken != "" {
			deadline = deadline.Add(30 * time.Second)
		}
		if token.AccessToken != "" && token.AccessToken != rejected && token.Expiry.After(deadline) {
			access = token.AccessToken
			return nil
		}
		if token.RefreshToken == "" {
			return authRequired(a.base)
		}
		// Supply only the refresh credential to force an exchange even on early 401.
		source := a.config.TokenSource(context.WithValue(ctx, oauth2.HTTPClient, flowcyHTTP),
			&oauth2.Token{RefreshToken: token.RefreshToken})
		fresh, err := source.Token()
		if err := a.saveGrant(ctx, root, fresh, err); err != nil {
			return err
		}
		access = fresh.AccessToken
		return nil
	})
	return access, err
}
