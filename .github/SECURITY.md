# Security Policy

## Scope

LifeOS is designed for private, self-hosted personal and family deployments. Security and data isolation are core design goals of both the Android client and the Fastify/SQLite server.

## Reporting a Vulnerability

If you discover a security vulnerability (for example: authentication bypass, cross-member data leakage, secret exposure, or unsafe sync/restore handling), **please do not open a public issue**.

Instead, please report it privately via one of the following channels:

1. **GitHub Security Advisories** (preferred): Open a private vulnerability report in the **Security → Advisories** tab of this repository.
2. **Maintainer Contact**: Reach out to the repository maintainer directly with reproduction details.

When reporting, please include:
- Affected component (`app/`, `server/`, or `deploy/`) and version/commit
- Clear reproduction steps or proof of concept
- Potential impact and any suggested remediation

## Deployment Security Best Practices

- Generate a cryptographically random `LIFEOS_ADMIN_KEY` (≥ 32 characters) before first launch.
- Never commit `.env`, Android signing keystores (`*.jks`, `key.properties`), SQLite databases, or backup archives.
- Bind `BIND_HOST` to a private interface (such as a Tailscale/WireGuard IP or `127.0.0.1` behind a TLS reverse proxy) rather than exposing port `3000` directly to the public internet.
- Protect `GET /metrics` with a strong `METRICS_TOKEN` if observability is enabled.
