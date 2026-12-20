"""Supply-chain hygiene for OCI images.

Replaces the aspect-driven syft+grype chain (`build --aspects=…` in .bazelrc)
with explicit, addressable build targets per image. Each component is a
regular rule so it's inspectable, query-able, and varies per image without
aspect_hints side-channels.
"""

load("@bazel_skylib//rules:diff_test.bzl", "diff_test")
load("@bazel_skylib//rules:write_file.bzl", "write_file")
load("@grype.bzl//grype:defs.bzl", "grype_scan", "grype_test")
load("@jq.bzl//jq:jq.bzl", "jq")
load("@rules_img//img:providers.bzl", "ImageSbomInfo")

# Components are routable by grype iff their purl prefix matches one of
# grype's ecosystem matchers (rpm/deb/apk for distro secdb; golang/npm/
# pypi/maven/gem/cargo/nuget/hex/bitnami/alpm for language/OS ecosystems
# via GHSA + provider DBs) OR they carry an explicit `cpe` field for the
# `stock` NVD-CPE matcher.
#
# Anything else — notably `pkg:generic/...` (upstream-binary deps like
# nodejs.org's prebuilt node tarball) and `pkg:github/...` (GitHub release
# downloads) — has no grype matcher and is a silent-zero hazard.
# Empirically verified: Node 18.0.0 produces 49+ grype matches with `cpe:`
# set, 0 without (pkg:generic/ no-match); `pkg:golang/golang.org/x/net@v0.15.0`
# produces 5 GHSA matches without cpe (golang matcher routes via GHSA).
# See ADR 0007's disqualification of SUSE/`bci-micro:16.0` and AlmaLinux
# `ID_LIKE` for the same fraud-by-silence anti-pattern.
#
# The matcher list is from grype/matcher/matchers.go's NewDefaultMatchers;
# keep in lock-step if grype gains/drops matchers (cf. //bazel/modules/grype).
#
# The images themselves (a `container` per platform manifest of an index) and
# the `operating-system` they run are no packages, and are exempt.
_SILENT_ZERO_FILTER = """
.components | map(
  select(
    (.type != "container" and .type != "operating-system") and
    ((.purl // "") | test("^pkg:(rpm|deb|apk|alpm|bitnami|cargo|gem|golang|hex|maven|npm|nuget|pypi)/") | not) and
    ((.cpe // "") == "")
  )
) | map({purl, name})
""".strip()

# Merges licences from a distro lockfile into the CycloneDX components.
#
# RPM repository metadata declares a licence per package, already as an SPDX
# *expression* (`MIT AND GPL-2.0-or-later`), which is why this lands in
# `licenses[].expression` rather than `license.id` — an id must be a single
# identifier. `rules_rpm`'s pin tool records it in the lockfile, so the licence
# is reviewable as a diff and no rpm has to be downloaded to learn it.
#
# Guarded on a `pkg:rpm/` purl: the lockfile is keyed by bare package name, and
# a name collision with a component from another ecosystem would otherwise
# attach the wrong licence.
_RPM_LICENSE_FILTER = """
. as [$sbom, $lock]
| ($lock.packages | map_values([.[] | .license // ""] | map(select(. != "")) | (first // ""))) as $licenses
| $sbom
| .components |= map(
    if ((.purl // "") | test("^pkg:rpm/")) and (($licenses[.name] // "") != "")
    then . + {licenses: [{expression: $licenses[.name]}]}
    else .
    end
  )
""".strip()

# apt publishes no licence field, so a Debian licence comes from each package's
# `copyright` file, resolved once by `knife apt licenses` and checked in. Those
# are single identifiers or free text, never expressions — hence `license.id`
# and `license.name` rather than `expression`.
#
# An entry present but empty means the package was inspected and its licence
# could not be determined, which is not the same as the package being absent.
# Both end up with no licence on the component; only one of them is a gap in
# the data rather than a gap in Debian.
_DEB_LICENSE_FILTER = """
. as [$sbom, $source]
| $source.packages as $licenses
| $sbom
| .components |= map(
    if ((.purl // "") | test("^pkg:deb/")) then
      ($licenses[.name] // {}) as $l
      | if ($l.spdx // "") != "" then . + {licenses: [{license: {id: $l.spdx}}]}
        elif ($l.name // "") != "" then . + {licenses: [{license: {name: $l.name}}]}
        else . end
    else . end
  )
""".strip()

_LICENSE_FILTERS = {
    "rpm": _RPM_LICENSE_FILTER,
    "deb": _DEB_LICENSE_FILTER,
}

# cosign's vulnerability scan record wrapped around grype's report: the
# scanner, the database it consulted, and when. See
# https://github.com/sigstore/cosign/blob/main/specs/COSIGN_VULN_ATTESTATION_SPEC.md.
#
# The report goes in whole, minus two things that are about the machine rather
# than the image: grype's dump of its own configuration, which carries the
# sandbox path it ran in, and the path of the SBOM it scanned, cut to the file
# name. An SBOM that describes an image (rules_img's do) makes grype report the
# image instead of the path, which is kept as it is. What the scanner *found* —
# matches, database, version — is as it wrote it.
#
# The database is named by when it was built. That is the freshness a reader
# needs, and it is what the pinned file in //bazel/include:oci.MODULE.bazel is
# named by; the URL is the listing it was pinned from.
_VULN_ATTESTATION_FILTER = """
{
  invocation: {parameters: [], uri: "", event_id: "", "builder.id": ""},
  scanner: {
    uri: ("pkg:github/anchore/grype@v" + .descriptor.version),
    version: .descriptor.version,
    db: {
      uri: "https://grype.anchore.io/databases/v6",
      version: .descriptor.db.status.built
    },
    result: (del(.descriptor.configuration) | .source.target |= (if type == "string" then (split("/") | last) else . end))
  },
  metadata: {scanStartedOn: .descriptor.timestamp, scanFinishedOn: .descriptor.timestamp}
}
""".strip()

# Several VEX documents into one OpenVEX document, for a single `openvex`
# attestation per image. Statements are concatenated and deduplicated — a debug
# variant's documents restate the release ones — under the first document's
# header, dated by the newest, with an id of the image's own. The per-document
# ids name the BUILD anchors the statements were authored under, which a
# consumer can still read in the sources.
_VEX_MERGE_FILTER = """
{
  "@context": .[0]["@context"],
  "@id": $id,
  author: .[0].author,
  timestamp: ([.[].timestamp] | max),
  version: 1,
  statements: ([.[].statements[]] | unique)
}
""".strip()

def vulnerability_attestation(base, scan, vex = None):
    """Predicates for `mirror_push`'s scan and VEX attestations.

    Generates `<base>_vuln` — cosign's vulnerability scan record around `scan`
    — and, when `vex` names any documents, `<base>_vex`, the OpenVEX document
    merged from them. The scan is attested unfiltered and the VEX separately:
    the record says what the scanner found, the VEX what this project makes
    of it, and a consumer (the Directory among them) joins the two. See ADR
    0015.

    Args:
      base: Target stem; the image's base label.
      scan: Label of a `grype_scan` JSON report.
      vex: Optional list of OpenVEX document labels (see //oci:vex.bzl).
    """
    jq(
        name = base + "_vuln",
        srcs = [scan],
        out = base + "_vuln.json",
        filter = _VULN_ATTESTATION_FILTER,
    )
    if vex:
        jq(
            name = base + "_vex",
            srcs = vex,
            out = base + "_vex.openvex.json",
            args = [
                "--slurp",
                "--arg",
                "id",
                "https://github.com/arkeros/distroless/blob/main/{}/BUILD#{}-vex".format(native.package_name(), base),
            ],
            filter = _VEX_MERGE_FILTER,
        )

# Names the operating system of an SBOM that doesn't, from the `distro`
# qualifier its deb packages share (`debian-unstable`: `debian`, version
# `unstable`). rules_img_sbom infers it from that qualifier only when the
# version starts with a digit, as `hummingbird-1` does, so it names
# Hummingbird but not the Debian unstable (sid) these images track. Trivy
# reads no operating system package of an SBOM without one. It still knows
# no advisories for sid, as it doesn't when it scans the image itself;
# grype's matches are the same with it or without.
_NAME_OS_FILTER = """
if any(.components[]; .type == "operating-system") then .
else
  ([.components[] | (.purl // "") | select(startswith("pkg:deb/")) | capture("[?&]distro=(?<d>[^&]+)").d] | unique) as $distros
  | if ($distros | length) == 1 then
      ($distros[0] | capture("^(?<name>[^-]+)-(?<version>.+)$")) as $os
      | .components += [{"bom-ref": ("os:" + $os.name + "@" + $os.version), type: "operating-system", name: $os.name, version: $os.version}]
    else . end
end
""".strip()

def _image_cyclonedx_impl(ctx):
    sbom = ctx.attr.image[ImageSbomInfo].sboms.get("cyclonedx")
    if sbom == None:
        fail("{} has no CycloneDX SBOM: register //oci:sbom, with \"cyclonedx\" in its formats".format(ctx.attr.image.label))
    return [DefaultInfo(files = depset([sbom.sbom]))]

_image_cyclonedx = rule(
    implementation = _image_cyclonedx_impl,
    doc = "The CycloneDX SBOM rules_img wrote for `image` (//oci:sbom_toolchain).",
    attrs = {
        "image": attr.label(mandatory = True, providers = [ImageSbomInfo]),
    },
)

def image_sbom(name, image, licenses = None, licenses_format = None):
    """The CycloneDX SBOM of an OCI image, as `mirror_push` attests it.

    The SBOM is the one rules_img writes for every image (//oci:sbom_toolchain):
    the `package_metadata` of the image's layers, merged by purl. For an image
    index it lists every platform manifest, each with the packages it ships,
    so an image built on one platform of it can inherit just those.

    Generates `name` (CycloneDX JSON), with `<name>_raw` and `<name>_clean`
    as the steps on the way.

    Args:
      name: The SBOM target.
      image: Label of the OCI image (`image_manifest` or `image_index`).
      licenses: Optional lockfile-derived licence source, joined into the
        SBOM's components by package name.
      licenses_format: "deb" or "rpm", the shape of `licenses`.
    """
    _image_cyclonedx(name = name + "_raw", image = image)

    # rules_img_sbom names a component `<purl-namespace>/<purl-name>`
    # ("debian/nginx" rather than "nginx", "hummingbird/glibc" rather than
    # "glibc"), which prevents grype's dpkg/rpm matcher from doing an
    # exact-direct-match against the Security Tracker secdb: syft reads the
    # prefixed name into `pkg.Name`, the tracker has no "debian/nginx" or
    # "hummingbird/glibc" entry, and the `upstream=<source>` fallback only
    # kicks in when source != name (grype's handleDefaultUpstream filters
    # name-equals-upstream qualifiers — package.go:492). Strip the prefix on
    # rpm+deb components so source==name packages (nginx, bash, busybox,
    # glibc, ...) get the same tracker coverage that `grype <image>` already
    # gives consumers via /var/lib/dpkg/status.d or
    # /usr/lib/sysimage/rpm/rpmdb.sqlite.
    jq(
        name = name + "_clean",
        srcs = [":" + name + "_raw"],
        out = name + "_clean.json",
        filter = '.components |= map(if (.purl // "") | test("^pkg:(rpm|deb)/") then .name |= sub("^[^/]+/"; "") else . end) | ' + _NAME_OS_FILTER,
    )

    if not licenses:
        native.alias(
            name = name,
            actual = ":" + name + "_clean",
        )
        return

    jq(
        name = name,
        srcs = [
            ":" + name + "_clean",
            licenses,
        ],
        out = name + ".json",
        args = ["--slurp"],
        filter = _LICENSE_FILTERS[licenses_format],
    )

def image_supply_chain(name, image, fail_on_severity = "high", ignore_cves = None, vex = None, database = "@grype_database", licenses = None, licenses_format = None, image_scans = None):
    """Attach SBOM + CVE scan + policy test to an OCI image.

    Generates the following targets:
        <name>_sbom               — CycloneDX 1.6 JSON, sourced from the build graph.
        <name>_cve_scan           — grype JSON report of the SBOM (artifact only).
        <name>_image_scan_<i>     — grype JSON report of each `image_scans`
                                    entry, scanned as a consumer would.
        <name>_gate_scan (only when `image_scans` is non-empty)
                                  — the matches of every scan above in one
                                    report; what the gates read.
        <name>_cve_test           — gates on `fail_on_severity`.
        <name>_cve_test_stale_ignores
                                  — fails when an `ignore_cves` entry no
                                    longer matches a scan CVE.
        <name>_cve_test_stale_vex (only when `vex` is non-empty)
                                  — fails when a VEX statement targets a
                                    CVE the scanner doesn't flag.
        <name>_vuln               — the scan as cosign's vulnerability scan
                                    record, for `mirror_push`.
        <name>_vex (only when `vex` is non-empty)
                                  — the VEX documents merged into one, for
                                    `mirror_push`.

    Args:
      name: Prefix of every generated target; by convention the image's name.
      image: Label of the OCI image. What its SBOM lists is what its layers'
        transitive deps declare in `PackageMetadataInfo` (Go modules via
        gazelle, .deb via rules_distroless's package_metadata patch, .rpm via
        rules_rpm).
      fail_on_severity: Threshold for `<name>_cve_test`. Default "high".
      ignore_cves: List of CVE IDs to allow-list (flat). Prefer `vex` for
        anything with a defensible justification.
      vex: List of OpenVEX 0.2.0 document labels (see //oci:vex.bzl).
        grype.bzl extracts each statement's CVE ID at action time and adds
        it to the suppression set. The companion `_stale_vex` test fires
        when a statement no longer matches a scan CVE.
      database: Grype vulnerability DB target. Default `@grype_database`.
      licenses: Optional lockfile-derived licence source for `image_sbom`.
      licenses_format: "deb" or "rpm", the shape of `licenses`.
      image_scans: Optional list of image labels carrying a docker-archive
        `tarball` output group (an `image_load` target), each scanned as a
        consumer would scan the published image. See below.
    """

    image_sbom(name = name + "_sbom", image = image, licenses = licenses, licenses_format = licenses_format)
    grype_scan(
        name = name + "_cve_scan",
        database = database,
        sbom = ":" + name + "_sbom",
    )

    # Two audiences see two scans. The SBOM scan is this project's: its
    # components carry the identity the build declared, and it is the scan
    # record `mirror_push` attests. A consumer who runs `grype <image>` gets
    # syft's reading of the image instead — /var/lib/dpkg/status.d, the
    # rpmdb, and its binary classifiers for whatever those do not list. The
    # two are meant to agree, and the gates read the union of both so that
    # the day they do not — a package the image describes differently from
    # the SBOM, a finding only a consumer would see — the gate goes red
    # rather than the consumer finding out. The attested record stays the
    # SBOM scan: it says what the scanner found in what was attested (ADR
    # 0015).
    gate_scan = ":" + name + "_cve_scan"
    if image_scans:
        for i, scanned in enumerate(image_scans):
            grype_scan(
                name = name + "_image_scan_%d" % i,
                database = database,
                image = scanned,
            )
        jq(
            name = name + "_gate_scan",
            srcs = [":" + name + "_cve_scan"] + [":" + name + "_image_scan_%d" % i for i in range(len(image_scans))],
            out = name + "_gate_scan.json",
            args = ["--slurp"],
            filter = "{matches: [.[].matches[]?]}",
        )
        gate_scan = ":" + name + "_gate_scan"
    grype_test(
        name = name + "_cve_test",
        fail_on_severity = fail_on_severity,
        ignore_cves = ignore_cves,
        scan_result = gate_scan,
        vex = vex,
    )
    vulnerability_attestation(name, ":" + name + "_cve_scan", vex)

    # Silent-zero gate. Fails when the SBOM carries components that grype
    # has no matcher for — see _SILENT_ZERO_FILTER above for the rationale.
    # This is the structural guard for ADR 0007's "no fraud-by-silence"
    # claim: a CVE scan that returns zero is only meaningful when every
    # component is actually being checked. Without this, a nodejs.org
    # tarball without `cpe` would pass `_cve_test` while silently skipping
    # every Node CVE in the world.
    #
    # Decomposed `jq` + `diff_test` instead of `jq_test` because jq_test's
    # error-message templating breaks on filters containing `""` and `(`,
    # which any non-trivial routability check inevitably has.
    jq(
        name = name + "_silent_zero_violations",
        srcs = [":" + name + "_sbom"],
        out = name + "_silent_zero_violations.json",
        filter = _SILENT_ZERO_FILTER,
    )
    write_file(
        name = name + "_silent_zero_expected",
        out = name + "_silent_zero_expected.json",
        # Trailing empty string forces a final newline so diff_test matches
        # jq's default trailing-newline output.
        content = ["[]", ""],
    )
    diff_test(
        name = name + "_cve_test_silent_zero",
        file1 = ":" + name + "_silent_zero_expected",
        file2 = ":" + name + "_silent_zero_violations",
        failure_message = "SBOM contains components with neither a secdb-routable purl (pkg:rpm|deb|apk) nor a `cpe` field. Attach a `cpe` attribute (@package_metadata//attributes:cpe.bzl) to its `package_metadata` target, as //images/nodejs:BUILD does.",
    )

    # The SBOM names its operating system. Trivy reads no operating system
    # package of an SBOM that doesn't (it reports `family="none"` and zero
    # packages), so a Trivy user would see an empty image.
    jq(
        name = name + "_operating_systems",
        srcs = [":" + name + "_sbom"],
        out = name + "_operating_systems.json",
        filter = '[.components[] | select(.type == "operating-system")] | length > 0',
    )
    write_file(
        name = name + "_operating_systems_expected",
        out = name + "_operating_systems_expected.json",
        content = ["true", ""],
    )
    diff_test(
        name = name + "_sbom_test_names_os",
        file1 = ":" + name + "_operating_systems_expected",
        file2 = ":" + name + "_operating_systems",
        failure_message = "The SBOM has no `operating-system` component. See `_NAME_OS_FILTER` in //oci:supply_chain.bzl.",
    )
