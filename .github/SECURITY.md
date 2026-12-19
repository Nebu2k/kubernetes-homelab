# Security Policy

This repository is the GitOps configuration of a private homelab. It is not
software for others to install, so there are no supported versions, releases or
security patches.

## Reporting a vulnerability

Please do not open a public issue. Report it privately through GitHub instead:
[Report a vulnerability](https://github.com/Nebu2k/kubernetes-homelab/security/advisories/new).

Worth reporting:

- credentials, tokens or keys committed in plain text (the `SealedSecret`
  manifests are encrypted and safe to publish)
- configuration that makes a service reachable from the internet that should
  not be
- weaknesses in the cluster setup that an outside attacker could use

Vulnerabilities in upstream Helm charts or container images belong with their
maintainers.

## What to expect

This is a one-person hobby project without a bug bounty. I read every report
and fix confirmed issues as soon as I can.
