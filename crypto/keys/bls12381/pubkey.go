// Package bls12381 provides a cosmos-sdk-compatible BLS12-381 public key type
// that implements cryptotypes.PubKey and proto.Message with proper protobuf
// registration so it can be packed into Any messages (required for gentx, etc).
package bls12381

import (
	"fmt"

	"github.com/cometbft/cometbft/v2/crypto/tmhash"

	"github.com/cosmos/cosmos-sdk/codec"
	cryptotypes "github.com/cosmos/cosmos-sdk/crypto/types"
)

const (
	KeyType    = "bls12_381"
	PubKeySize = 96 // BLS12-381 uncompressed public key size (P1Affine.Serialize() is 96 bytes)
	PubKeyName = "tendermint/PubKeyBls12381"
)

var (
	_ cryptotypes.PubKey   = &PubKey{}
	_ codec.AminoMarshaler = &PubKey{}
)

// Address returns the first 20 bytes of SHA256 hash of the raw pubkey bytes.
func (pk *PubKey) Address() cryptotypes.Address {
	if len(pk.Key) != PubKeySize {
		panic(fmt.Sprintf("pubkey is incorrect size: expected %d, got %d", PubKeySize, len(pk.Key)))
	}
	return cryptotypes.Address(tmhash.SumTruncated(pk.Key))
}

// Bytes returns the raw public key bytes.
func (pk *PubKey) Bytes() []byte {
	return pk.Key
}

// VerifySignature - signature verification is handled by the CometBFT layer.
func (pk *PubKey) VerifySignature(_, _ []byte) bool {
	return false
}

// Equals checks two BLS public keys for equality.
func (pk *PubKey) Equals(other cryptotypes.PubKey) bool {
	if pk.Type() != other.Type() {
		return false
	}
	otherBytes := other.Bytes()
	if len(pk.Key) != len(otherBytes) {
		return false
	}
	for i := range pk.Key {
		if pk.Key[i] != otherBytes[i] {
			return false
		}
	}
	return true
}

// Type returns the key type string.
func (pk *PubKey) Type() string {
	return KeyType
}

// String returns a hex representation of the key.
func (pk *PubKey) String() string {
	return fmt.Sprintf("PubKeyBls12381{%X}", pk.Key)
}

// MarshalAmino overrides Amino binary marshaling.
func (pk PubKey) MarshalAmino() ([]byte, error) {
	return pk.Key, nil
}

// UnmarshalAmino overrides Amino binary marshaling.
func (pk *PubKey) UnmarshalAmino(bz []byte) error {
	if len(bz) != PubKeySize {
		return fmt.Errorf("invalid bls12381 pubkey size, expected %d got %d", PubKeySize, len(bz))
	}
	pk.Key = bz
	return nil
}

// MarshalAminoJSON overrides Amino JSON marshaling.
func (pk PubKey) MarshalAminoJSON() ([]byte, error) {
	return pk.MarshalAmino()
}

// UnmarshalAminoJSON overrides Amino JSON marshaling.
func (pk *PubKey) UnmarshalAminoJSON(bz []byte) error {
	return pk.UnmarshalAmino(bz)
}
