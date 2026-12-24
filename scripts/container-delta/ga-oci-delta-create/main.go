// ga-oci-delta-create — create an OCI delta artifact from two OCI image archives (builder
// side of the WP6 container delta). Library use of containers/oci-delta only (our pinned
// fork, see ../build-ga-oci-delta-apply.sh): CreateDelta between two oci-archive files (bare paths: a ":" in a path is never split), no
// container storage, no user namespace, no re-exec. Counterpart of ga-oci-delta-apply.
//
//	ga-oci-delta-create <old.oci-archive> <new.oci-archive> <out.ocidelta> <tmpdir>
//
// The options are the defaults of `oci-delta create` (bsdiff, outer level and zstd levels
// left to tar-diff, caps 128 / 192 MiB), so a delta made here equals one made by the CLI.
// Exit codes: 0 created, 1 failed, 2 usage. The last line on stdout is machine readable:
//
//	stats: old_layers=N new_layers=N processed_layers=N skipped_layers=N processed_layer_bytes=N tardiff_layer_bytes=N original_layer_bytes=N
//
// A failed run removes the partial <out.ocidelta> it created.
package main

import (
	"fmt"
	"log/slog"
	"os"

	ocidelta "github.com/containers/oci-delta/pkg/oci-delta"
)

func main() {
	if len(os.Args) != 5 {
		fmt.Fprintln(os.Stderr, "usage: ga-oci-delta-create <old.oci-archive> <new.oci-archive> <out.ocidelta> <tmpdir>")
		os.Exit(2)
	}
	out := os.Args[3]
	_, statErr := os.Lstat(out)
	existed := statErr == nil
	log := slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelInfo}))
	st, err := run(os.Args[1], os.Args[2], out, os.Args[4], log)
	if err != nil {
		if !existed {
			os.RemoveAll(out)
		}
		fmt.Fprintf(os.Stderr, "ga-oci-delta-create: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("stats: old_layers=%d new_layers=%d processed_layers=%d skipped_layers=%d processed_layer_bytes=%d tardiff_layer_bytes=%d original_layer_bytes=%d\n",
		st.OldLayers, st.NewLayers, st.ProcessedLayers, st.SkippedLayers, st.ProcessedLayerBytes, st.TarDiffLayerBytes, st.OriginalLayerBytes)
}

func run(oldRef, newRef, out, tmp string, log *slog.Logger) (*ocidelta.CreateStats, error) {
	oldR, err := ocidelta.OpenOCIReader(oldRef, tmp, log)
	if err != nil {
		return nil, fmt.Errorf("old image: %w", err)
	}
	defer oldR.Close()
	newR, err := ocidelta.OpenOCIReader(newRef, tmp, log)
	if err != nil {
		return nil, fmt.Errorf("new image: %w", err)
	}
	defer newR.Close()
	w, err := ocidelta.OpenOCIWriter(out)
	if err != nil {
		return nil, err
	}
	zstdLevel, window, maxZstd, maxBsdiff := -1, 0, 128, 192 // the CLI's flag defaults
	st, err := ocidelta.CreateDelta(oldR, newR, w, ocidelta.CreateOptions{
		TmpDir:             tmp,
		Signatures:         ocidelta.ExtractedSignatures(newR),
		ZstdDiffLevel:      &zstdLevel,
		ZstdDiffWindowMiB:  &window,
		MaxZstdDiffSizeMiB: &maxZstd,
		MaxBsdiffSizeMiB:   &maxBsdiff,
	}, log)
	if err != nil {
		w.Close()
		return nil, err
	}
	if err := w.Close(); err != nil {
		return nil, fmt.Errorf("write output: %w", err)
	}
	return st, nil
}
