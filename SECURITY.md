# Security policy

## Supported versions

Only the latest release receives fixes.

## Reporting a vulnerability

Please report security issues privately through GitHub's
"Report a vulnerability" button (Security tab of this repository) instead of
opening a public issue. Include the affected file, a description of the
problem and steps to reproduce it. You can expect an initial response within
a few days.

## Scope notes

- Never commit a filled-in `.env`; it contains API credentials and secrets.
  Only `.env.example` files with placeholders belong in the repository.
- Plex backup snapshots include an archive of `/etc` (SSH host keys, other
  secrets). Treat the backup disk as sensitive.
- The local AI services (Ollama, SearXNG, Crawl4AI) have no authentication.
  The template binds them to `127.0.0.1` by default; keep it that way unless
  they are protected by a firewall or an authenticating reverse proxy.
