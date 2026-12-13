package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

// People download a fixed address and check it with the file beside it, so
// both have to be the bundle just published; an earlier bundle has to stay
// where its own name says.
func TestPublishBundle(t *testing.T) {
	m := newMemStore()
	file := filepath.Join(t.TempDir(), "onctl-offline-x86_64.tar")
	for _, body := range []string{"first", "second"} {
		if err := os.WriteFile(file, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
		got, err := newPublisher(m).publishBundle(context.Background(), file)
		if err != nil {
			t.Fatal(err)
		}
		sum := sha256.Sum256([]byte(body))
		sha := hex.EncodeToString(sum[:])
		if got != sha {
			t.Errorf("published sha %s, want %s", got, sha)
		}
		for key, want := range map[string]string{
			"offline/latest/onctl-offline-x86_64.tar":          body,
			"offline/latest/onctl-offline-x86_64.tar.sha256":   sha + "  onctl-offline-x86_64.tar\n",
			"offline/onctl-offline-x86_64-" + sha[:7] + ".tar": body,
		} {
			if string(m.objects[key]) != want {
				t.Errorf("%s holds %q, want %q", key, m.objects[key], want)
			}
		}
	}
	first := sha256.Sum256([]byte("first"))
	if key := "offline/onctl-offline-x86_64-" + hex.EncodeToString(first[:])[:7] + ".tar"; string(m.objects[key]) != "first" {
		t.Errorf("the first bundle is gone from %s", key)
	}
}

type failingCopy struct{ *memStore }

func (failingCopy) Copy(context.Context, string, string, map[string]string) error {
	return errors.New("no")
}

// A checksum that doesn't match the download reads as tampering, so it must
// not move when the bundle didn't.
func TestPublishBundleKeepsTheChecksumWhenItFails(t *testing.T) {
	m := newMemStore()
	file := filepath.Join(t.TempDir(), "b.tar")
	if err := os.WriteFile(file, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := newPublisher(failingCopy{m}).publishBundle(context.Background(), file); err == nil {
		t.Fatal("no error")
	}
	if _, ok := m.objects["offline/latest/b.tar.sha256"]; ok {
		t.Error("the checksum was written for a bundle that wasn't")
	}
}
