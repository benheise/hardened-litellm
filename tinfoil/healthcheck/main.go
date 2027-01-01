// Command healthcheck exits 0 when the proxy in this container holds a
// verified connection to a Tinfoil enclave. The image has no wget or curl.
package main

import (
	"fmt"
	"net/http"
	"os"
	"time"
)

func main() {
	client := http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{}}
	answer, err := client.Get("http://127.0.0.1:3301/healthz")
	if err == nil && answer.StatusCode != http.StatusOK {
		err = fmt.Errorf("%s", answer.Status)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
