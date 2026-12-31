// Engine check of the sbom-sign-scan crypto run: one SHA-256 call through crypto/sha256.
package main

import (
	"crypto/sha256"
	"fmt"
)

func main() {
	sum := sha256.Sum256([]byte("engine check"))
	fmt.Println(len(sum))
}
