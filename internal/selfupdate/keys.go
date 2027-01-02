package selfupdate

import (
	"crypto/ed25519"
	"encoding/hex"
)

// ProductionKeys maps key_id -> Ed25519 public key authorised to sign
// simgated releases. The matching private keys never live on devices or in
// this repository (the build key is kept in the operator workspace); rotate
// by adding a new key_id here and signing newer releases with it.
var ProductionKeys = map[string]ed25519.PublicKey{
	"simgate-2027": mustHexPublicKey("2c08e0266c942d05f657b7b2aba87ecf75edcd8185f267aecd75b85bcc0ddc53"),
}

func mustHexPublicKey(s string) ed25519.PublicKey {
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != ed25519.PublicKeySize {
		panic("selfupdate: invalid embedded public key")
	}
	return ed25519.PublicKey(b)
}
