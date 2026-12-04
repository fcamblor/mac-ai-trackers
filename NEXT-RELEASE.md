### Claude Desktop: no more Keychain prompt loop
- The Claude Desktop connector no longer asks for Keychain access over and over. After a missed or denied dialog, Keychain reads are paused instead of retried on every poll.
- The Safe Storage key is kept when only the token parsing fails, so a transient parsing error doesn't trigger a new prompt.
- A Claude Desktop profile whose token cache can't be decrypted is now skipped instead of blocking the others.

### Keychain key status in Settings
- Claude Desktop settings now show the status of the Keychain key, and tell you when the Safe Storage key no longer matches the token cache.
