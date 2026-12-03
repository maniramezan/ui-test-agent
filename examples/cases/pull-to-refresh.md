# Pulling the task list down refreshes it

- Platforms: ios, android
- Backends: moq
- Sign-in: user@example.com

## Steps

1. Sign in.
2. Pull the task list down.

## Expected

- The tasks are still listed.
- The pull asked for the list exactly once, with the bearer token, and the server refused nothing.
