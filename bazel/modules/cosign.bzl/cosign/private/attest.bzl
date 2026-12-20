"""Implementation of `cosign_attest`."""

_DOC = """Attach an in-toto attestation (e.g. SLSA provenance, SBOM) to an OCI
image at a remote registry.

```starlark
load("@rules_img//img:image.bzl", "image_index")
load("@cosign.bzl//cosign:defs.bzl", "cosign_attest")

image_index(name = "image", ...)

cosign_attest(
    name = "image_attest_sbom",
    image = ":image",
    repository = "ghcr.io/arkeros/distroless/distroless/static",
    type = "cyclonedx",
    predicate = ":image_sbom",
)
```

Run with `bazel run :image_attest_sbom`. Same key-mode rules as
`cosign_sign`: keyless by default, KMS / file-key via `COSIGN_KEY`.
"""

_VALID_TYPES = ["slsaprovenance", "slsaprovenance02", "slsaprovenance1", "spdx", "spdxjson", "cyclonedx", "link", "vuln", "openvex", "custom"]

_attrs = {
    "image": attr.label(
        mandatory = True,
        doc = "Label of the image to attest. Must expose a `digest` output group.",
    ),
    "repository": attr.string(
        doc = (
            "Registry + repository path the attestation will be pushed to, e.g. " +
            "`ghcr.io/arkeros/distroless/distroless/static`. Must NOT contain a tag or digest."
        ),
    ),
    "type": attr.string(
        mandatory = True,
        values = _VALID_TYPES,
        doc = "Attestation predicate type. Passed to `cosign attest --type=<type>`.",
    ),
    "predicate": attr.label(
        mandatory = True,
        allow_single_file = True,
        doc = "Label of the predicate file (e.g. SLSA provenance JSON, CycloneDX SBOM).",
    ),
    "signing_config": attr.label(
        allow_single_file = [".json"],
        doc = (
            "A Sigstore signing config (`signing_config.v0.2.json`): the Fulcio " +
            "and Rekor endpoints to sign with. Passed as `--signing-config`, so " +
            "cosign does not fetch it from TUF, whose on-disk cache concurrent " +
            "cosign processes race to write. Set it together with `trusted_root`."
        ),
    ),
    "trusted_root": attr.label(
        allow_single_file = [".json"],
        doc = (
            "A Sigstore trusted root (`trusted_root.json`), passed as " +
            "`--trusted-root`: what cosign checks the signature against after " +
            "signing, without fetching it from TUF."
        ),
    ),
    "_attest_sh_tpl": attr.label(
        default = "//cosign/private:attest.sh.tpl",
        allow_single_file = True,
    ),
}

def _validate_repository(repository):
    if repository.find(":") != -1 or repository.find("@") != -1:
        fail("`repository` must not contain a tag or digest, got: {}".format(repository))

def _trust_args(ctx):
    """`--signing-config` and `--trusted-root`, and the files they name."""
    args, files = [], []
    if bool(ctx.file.signing_config) != bool(ctx.file.trusted_root):
        fail("{}: set `signing_config` and `trusted_root` together; with only one, cosign still fetches the other from TUF".format(ctx.label))
    if ctx.file.signing_config:
        args.extend(["--signing-config", ctx.file.signing_config.short_path])
        args.extend(["--trusted-root", ctx.file.trusted_root.short_path])
        files.extend([ctx.file.signing_config, ctx.file.trusted_root])
    return args, files

def _cosign_attest_impl(ctx):
    if ctx.attr.repository:
        _validate_repository(ctx.attr.repository)

    cosign = ctx.toolchains["@cosign.bzl//cosign:toolchain"]
    digest_files = ctx.attr.image[OutputGroupInfo].digest.to_list()
    if len(digest_files) != 1:
        fail("Expected exactly 1 file in `digest` output group of {}, got {}".format(
            ctx.attr.image.label,
            len(digest_files),
        ))
    digest_file = digest_files[0]

    fixed_args = [
        "--type",
        ctx.attr.type,
        "--predicate",
        ctx.file.predicate.short_path,
    ]
    if ctx.attr.repository:
        fixed_args.extend(["--repository", ctx.attr.repository])
    trust_args, trust_files = _trust_args(ctx)
    fixed_args.extend(trust_args)

    executable = ctx.actions.declare_file("cosign_attest_{}.sh".format(ctx.label.name))
    ctx.actions.expand_template(
        template = ctx.file._attest_sh_tpl,
        output = executable,
        is_executable = True,
        substitutions = {
            "{{cosign_path}}": cosign.cosign_info.cosign_binary.short_path,
            "{{digest_file}}": digest_file.short_path,
            "{{fixed_args}}": " ".join([repr(a) for a in fixed_args]),
        },
    )

    runfiles = ctx.runfiles(files = [digest_file, ctx.file.predicate] + trust_files)
    runfiles = runfiles.merge(cosign.default.default_runfiles)

    return [
        DefaultInfo(executable = executable, runfiles = runfiles),
        # The predicate on its own, for a caller deciding whether to run this
        # at all: CI compares it with what the registry already carries before
        # adding another attestation to a digest.
        OutputGroupInfo(predicate = depset([ctx.file.predicate])),
    ]

cosign_attest = rule(
    implementation = _cosign_attest_impl,
    attrs = _attrs,
    doc = _DOC,
    executable = True,
    toolchains = ["@cosign.bzl//cosign:toolchain"],
)
