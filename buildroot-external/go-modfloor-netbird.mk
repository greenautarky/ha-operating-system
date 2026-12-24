# Go module floors that only NetBird needs (GA carry; BOSv1.6.2 FINAL no. 5).
# Read by scripts/go-modbump.sh next to go-modfloor.mk (same one-line format, same variable
# name; this file is NOT included by make). NetBird v0.80.0 embeds
#   github.com/pion/dtls/v3 v3.0.9  CVE-2026-135388, -135389 (CRITICAL: DTLS peer impersonation,
#                                   client-auth bypass, fixed in 3.1.13 / 3.1.14), -135390, -135392
#   google.golang.org/grpc v1.80.0  CVE-2026-84304, -84445, GHSA-hrxh-6v49-42gf (fixed in 1.83.2)
#   github.com/grpc-ecosystem/grpc-gateway/v2 v2.26.3  CVE-2026-37236 (CRITICAL: a request header can
#                                   rewrite the HTTP method, fixed in 2.29.0)
#                                   2.29.0 only adds an option to switch that off. The one user in
#                                   the client is the JSON socket (--enable-json-socket), off by
#                                   default and not enabled in our image: do not enable it.
# and no NetBird release fixes them (v0.80.0 is the pin). grpc 1.83.2 needs otel 1.44.0.
# github.com/pion/dtls/v2 v2.2.10 (also in the binary, only helper packages) has no fixed release.
GA_GO_MODFLOOR += github.com/pion/dtls/v3@v3.1.14
GA_GO_MODFLOOR += google.golang.org/grpc@v1.83.2
GA_GO_MODFLOOR += github.com/grpc-ecosystem/grpc-gateway/v2@v2.29.0
GA_GO_MODFLOOR += go.opentelemetry.io/otel@v1.44.0
