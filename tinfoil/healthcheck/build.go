package main

// Run by the Dockerfile. "go generate" fills in the release without a shell,
// which the image that it runs in may not have.
//go:generate go install "-ldflags=-s -w -buildid= -X main.buildVersion=$RELEASE" github.com/tinfoilsh/tinfoil-proxy@$RELEASE
