# rules_img writes the SBOM

**Status:** Accepted, 2026-12-20.

The CycloneDX SBOM of every image is the one rules_img writes for it, through
the `rules_img_sbom` toolchain registered as `//oci:sbom`. It is made from the
`package_metadata` of the image's layers alone: the build graph is the source
of truth, and no scanner reads the layers to produce it. `image_sbom`
(//oci:supply_chain.bzl) takes that document from the image, strips the
`<namespace>/` from rpm and deb names, and joins the lockfile licences, as it
did before. The gate, the scan and VEX attestations and `mirror_push` read it
unchanged.

## Why

The SBOM `mirror_push` attested for an index was one walk over every
architecture at once. It listed `aarch64` and `x86_64` packages side by side,
and said nothing about which platform manifest shipped which. An image built
on one platform of the mirror cannot inherit that: rules_img (in astrograde)
found the attestation, read it, and could only refer to it. Its packages came
from a syft scan of the base's layers instead, which is the content scan the
SBOM was meant to replace.

rules_img's SBOM of an index has a `container` component for each platform
manifest, named by its digest, with that manifest's packages under it. A
consumer of `ghcr.io/arkeros/distroless/*` built with rules_img now inherits
the packages of exactly the platform it builds on.

Every SBOM also names its `operating-system`. rules_img_sbom infers it from
the `distro` qualifier of the packages' purls, but only when the version
starts with a digit: `hummingbird-1` gives `hummingbird` 1, while the
`debian-unstable` of the Debian unstable (sid) these images track gives
nothing. `image_sbom` names that one itself (`_NAME_OS_FILTER`: `debian`,
version `unstable`), and `<image>_sbom_test_names_os` holds every image to it.
Without the component Trivy reads no operating system package from the SBOM
(`family="none"`, zero packages).

## Decisions

### `package_metadata` only, no layer scan

`sources = ["base_sbom", "package_metadata"]`. Every package in these images
is declared where it is fetched: rpms by rules_rpm, debs by the
rules_distroless template, the Node and Temurin tarballs by their
`package_metadata`. A layer scan would only find what a declaration missed,
and the consumer scan the gate already runs (`image_scans`) is the check for
that.

### Upstream's `cpe` attribute, and one patch to read it

`package_metadata` 0.0.16 has a `cpe` attribute
(`@package_metadata//attributes:cpe.bzl`), so the three patches that added
our own (`package_metadata_cpe.patch` and the two `supply_chain_go_*_cpe`
patches) are gone. rules_img_sbom does not read the attribute yet, and a
`pkg:generic/` package without a CPE is one the silent-zero gate rejects.
`rules_img_sbom_cpe.patch` adds the read. The released module downloads
img-sbom prebuilt and cannot be patched, so it is built from source: a
`git_override` of the last commit to change it, which takes rules_go 0.66,
syft 1.58 in `go_deps`, and rules_img_sbom's own syft patch (a superset of
the `syft.patch` it replaces).

### `supply_chain_tools` goes

Its `sbom` and `cyclonedx` rules were the previous generator. With them go
the `archive_override`s of `supply_chain_tools` and `supply-chain-go`, and
`supply_chain_tools_rule_filters_rpm.patch`: rules_img's own copy of the
`gather_metadata` aspect does not list rules_rpm's tools as components (the
SBOMs of the Hummingbird images have the same purls as before, and no
`pkg:golang/` ones).

## Checked

On `bash` and `nodejs24` (Hummingbird), the new SBOM has the same purls, the
same licences and the same CPEs as the old one, plus the `container` and
`operating-system` components. grype, on the pinned database, reports the same
17 findings (CVE, package and version) on both. Every test passes, the CVE
gates, the silent-zero gates and `nginx_cpe_canary_test` among them.

## Consequences

- The vulnerability attestation keeps grype's `source.target` as it is when
  it is an image (an SBOM that describes an image makes grype report the
  image instead of the SBOM's path).
- `_SILENT_ZERO_FILTER` exempts `container` and `operating-system`
  components, which are no packages.
- Naming Debian unstable does not make Trivy find its vulnerabilities: Trivy
  has no advisories for sid ("This OS version is not on the EOL list"), and
  reports none on the SBOM, as it reports none scanning the image itself.
  grype has a `debian:unstable` namespace, and finds the same 57 on
  `bash_nonroot_debian` with the component as without it.
- `.bazelrc` sets `push_automatic_referrers=disabled`: `mirror_push` attests
  the SBOM with cosign, and rules_img does not push its own as a referrer.
- When rules_img_sbom reads the `cpe` attribute itself, the patch and the
  `git_override` go, and the prebuilt module comes back.
- Licences still come from the lockfiles through `jq`. Declaring them on
  `package_metadata` (upstream's `license` attribute takes the rpm lockfile's
  SPDX expressions as they are) is the next step; Debian's free-text
  licences have no such form yet.
