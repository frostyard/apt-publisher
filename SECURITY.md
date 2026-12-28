# Security policy

apt-publisher is the single writer of the Frostyard APT repository at
`https://repository.frostyard.org/debian/`, which every Frostyard host
installs packages from.

## Reporting a vulnerability

The repository is public. Do not report a vulnerability in an issue, a pull
request or a discussion: everyone sees those. Do not post credentials, keys or
logs that contain them.

- Open the Security tab, https://github.com/frostyard/apt-publisher/security,
  and click **Report a vulnerability** (GitHub's private vulnerability
  reporting).
- If the Security tab has no report form, email the maintainer:
  bketelsen@gmail.com.

Tell us what you can: the component, the version or commit, what an attacker
can do, and the smallest way to reproduce it. We will answer with what we
found and when a fix lands.

If a credential may be exposed, say so in the first line, and rotate it before
you send the details.

## Supported versions

The repository makes no releases. `main` is what runs, and fixes land on
`main`; only the current `main` gets fixes. A published package comes from a
producer's release and is supported by that producer.

## Scope

In scope:

- the signing key, its material in the `apt-repository` environment, and the
  published keyring `keys/frostyard.gpg`;
- producer verification: `scripts/fetch-release.sh`, the attestation policy
  in `config/producers.tsv` column 4, and the routing rules in
  `scripts/publish.sh`;
- the R2 and Cloudflare credentials held in the `apt-repository`
  environment, and the `DISPATCH_TOKEN` that notifies downstream
  repositories;
- the published repository itself: its indexes, its keyring and the paths
  under `https://repository.frostyard.org/debian/`.

Out of scope: a package's own bugs (report those to its producer), and the
frozen legacy repogen `stable` suite, which this publisher no longer reads
or writes.
