// ga-oci-delta-apply — apply an OCI delta artifact to a source directory and write the
// reconstructed image as an OCI layout. Library use of containers/oci-delta only (our
// pinned fork, see ../build-ga-oci-delta-apply.sh): no container storage, so no user
// namespace and no re-exec. It runs as root inside the helper container ga_manager starts.
//
//	ga-oci-delta-apply <delta> <out.oci> <tmpdir> <source-root>
//
// Exit codes: 0 applied, 1 refused or failed, 2 usage. The last two lines on stdout are
// metrics read by the caller: the peak resident set (VmHWM) and the timing line.
package main

import (
	"bytes"
	"fmt"
	"log/slog"
	"os"
	"time"

	ocidelta "github.com/containers/oci-delta/pkg/oci-delta"
)

func main() {
	if os.Geteuid() != 0 {
		fmt.Fprintln(os.Stderr, "ga-oci-delta-apply: refusing to run as a non-root user (euid != 0)")
		os.Exit(1)
	}
	if len(os.Args) != 5 {
		fmt.Fprintln(os.Stderr, "usage: ga-oci-delta-apply <delta> <out.oci> <tmpdir> <source-root>")
		os.Exit(2)
	}
	t := time.Now()
	log := slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelInfo}))
	err := run(os.Args[1], os.Args[2], os.Args[3], os.Args[4], log)
	b, _ := os.ReadFile("/proc/self/status")
	for _, l := range bytes.Split(b, []byte("\n")) {
		if bytes.HasPrefix(l, []byte("VmHWM")) {
			fmt.Printf("%s\n", l)
		}
	}
	fmt.Printf("apply took %.0f s, error: %v\n", time.Since(t).Seconds(), err)
	if err != nil {
		os.Exit(1)
	}
}

func run(in, out, tmp, src string, log *slog.Logger) error {
	r, err := ocidelta.OpenOCIReader(in, tmp, log)
	if err != nil {
		return err
	}
	d, err := ocidelta.ParseDeltaArtifact(r, log)
	if err != nil {
		return err
	}
	defer d.Close()
	w, err := ocidelta.OpenOCIWriter(out)
	if err != nil {
		return err
	}
	if err := ocidelta.ApplyDelta(d, w, ocidelta.NewFilesystemDataSource(src), ocidelta.ApplyOptions{TmpDir: tmp}, log); err != nil {
		return err
	}
	return w.Close()
}
