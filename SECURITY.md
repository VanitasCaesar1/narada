# Security policy

Narada is pre-0.1. Only the latest commit on `main` receives security fixes.

## Reporting a vulnerability

Please do not open a public issue for a security problem. Use GitHub's private vulnerability reporting: open the repository's **Security** tab and choose **Report a vulnerability**.

Include what you found, how to reproduce it, and the version or commit. You will get an acknowledgement, and we will keep you informed until the issue is fixed and disclosed.

## Security documents

- [Threat model](docs/security/threat-model.md): what Narada protects, its trust boundaries and entry points, and the threats at each boundary with their mitigations or open items.
- [OWASP ASVS 4.0.3 level 2 checklist](docs/security/asvs-l2.md): every level 2 requirement, marked met, not applicable or open, with where it is met.

Open items in both documents are gaps we already know about; each is to be tracked as an issue.
