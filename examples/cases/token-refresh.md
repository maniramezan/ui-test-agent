# An expired token is refreshed once

- Platforms: ios, android
- Backends: moq
- Sign-in: user@example.com

## Steps

1. The first request for the task list answers 401, as for an expired token.
2. Sign in.

## Expected

- The tasks are listed.
- Sign-in sent the email and password that were typed.
- The token was refreshed exactly once.
- The list was asked for exactly twice, each time with a bearer token for the same user, and the
  retry sent a newer token than the first call.
