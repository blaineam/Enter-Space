module rcloneServer/scryptcache

go 1.26.0

// We include our own scrypt implementation to avoid circular dependencies.
// Only need pbkdf2 from the crypto package for key derivation.
require golang.org/x/crypto v0.57.0
