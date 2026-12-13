package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// The offline bundle: one file that sets an air-gapped Firecracker host up,
// made by `onctl offline-bundle build` from the published images (see
// .github/workflows/offline-bundle.yml). It isn't an image, so it has no
// manifest and isn't in the index.

// bundlePrefix is where bundles are in the public bucket.
const bundlePrefix = "offline/"

// bundleKeys is where the bundle in file, with this sha256, is published:
// under its own name for good, and at the address people download from,
// with a checksum file beside it.
func bundleKeys(file, sha string) (own, latest, checksum string) {
	base := filepath.Base(file)
	ext := filepath.Ext(base)
	latest = bundlePrefix + "latest/" + base
	return bundlePrefix + strings.TrimSuffix(base, ext) + "-" + sha[:7] + ext, latest, latest + ".sha256"
}

// publishBundle uploads the bundle in file and returns its sha256. The
// checksum goes last, so a failed upload leaves the previous bundle with
// the previous checksum.
func (p *publisher) publishBundle(ctx context.Context, file string) (string, error) {
	sha, size, err := imageIdentity(file)
	if err != nil {
		return "", err
	}
	if size > maxObjectBytes {
		return "", fmt.Errorf("%s is %d bytes, over the %d a single upload allows", file, size, int64(maxObjectBytes))
	}
	f, err := os.Open(file)
	if err != nil {
		return "", err
	}
	defer func() { _ = f.Close() }()
	own, latest, checksum := bundleKeys(file, sha)
	meta := map[string]string{metaSHA256: sha}
	log.Printf("uploading %s (%d MiB)", own, size>>20)
	if err := p.store.Put(ctx, own, f, size, "application/x-tar", meta); err != nil {
		return "", err
	}
	log.Printf("updating %s", latest)
	if err := p.store.Copy(ctx, own, latest, meta); err != nil {
		return "", err
	}
	line := sha + "  " + filepath.Base(file) + "\n" // sha256sum -c's format
	return sha, p.store.Put(ctx, checksum, strings.NewReader(line), int64(len(line)), "text/plain", nil)
}

func runPublishBundle(args []string) error {
	fs := flag.NewFlagSet("publish-bundle", flag.ExitOnError)
	_ = fs.Parse(args)
	if fs.NArg() != 1 {
		return fmt.Errorf("a bundle file is required\n%s", usage)
	}
	store, err := storeFromEnv()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Minute)
	defer cancel()
	sha, err := newPublisher(store).publishBundle(ctx, fs.Arg(0))
	if err != nil {
		return err
	}
	fmt.Printf("published %s: %s\n", filepath.Base(fs.Arg(0)), sha)
	return nil
}
