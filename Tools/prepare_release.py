#!/usr/bin/env python3
"""Package an existing ARM iOS Core ML build for both model repositories."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import tarfile
from urllib.parse import quote, urlencode
from zipfile import ZIP_STORED, ZipFile

FILENAME = "sharp-768-group4.mlmodelc.tar"
MAX_BYTES = 300_000_000
ATTRIBUTION = (
    "Apple Machine Learning Research Model is licensed under the "
    "Apple Machine Learning Research Model License Agreement."
)


def digest(path):
    sha256 = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha256.update(chunk)
    return sha256.hexdigest()


def build_archive(model, archive):
    with tarfile.open(archive, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for path in sorted(model.rglob("*")):
            if path.is_symlink():
                raise ValueError(f"Symlink in compiled Core ML directory: {path}")
            if path.is_dir():
                continue
            if not path.is_file():
                raise ValueError(f"Unexpected model entry: {path}")
            relative = path.relative_to(model).as_posix()
            if path.name == ".DS_Store" or path.name.startswith("._"):
                continue
            info = tarfile.TarInfo(relative)
            info.size = path.stat().st_size
            info.mode = 0o644
            with path.open("rb") as stream:
                tar.addfile(info, stream)
    if archive.stat().st_size > MAX_BYTES:
        raise ValueError(f"Archive exceeds {MAX_BYTES} bytes")


def mirrors_for(args):
    hf = (
        "huggingface.co/" + quote(args.hugging_face, safe="/")
        if args.hugging_face else ""
    )
    ms = quote(args.modelscope, safe="/") if args.modelscope else ""
    mirrors = []
    if hf:
        revision = quote(args.hf_revision, safe="")
        mirrors.append({
            "id": "Hugging Face",
            "url": f"https://{hf}/resolve/{revision}/{FILENAME}",
            "accessPage": f"https://{hf}",
            "authorization": "bearer",
        })
    if ms:
        query = urlencode({"Revision": args.ms_revision, "FilePath": FILENAME})
        mirrors.append({
            "id": "ModelScope",
            "url": f"https://modelscope.cn/api/v1/models/{ms}/repo?{query}",
            "accessPage": f"https://modelscope.cn/models/{ms}",
            "authorization": "modelscopeToken",
        })
    return mirrors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path, help="Existing iOS .mlmodelc directory")
    parser.add_argument("output", type=Path, help="New staging directory outside Git clones")
    parser.add_argument("--license", type=Path, required=True, help="Unmodified upstream LICENSE_MODEL")
    parser.add_argument("--hugging-face", metavar="OWNER/REPO")
    parser.add_argument("--modelscope", metavar="OWNER/REPO")
    parser.add_argument("--hf-revision", default="main")
    parser.add_argument("--ms-revision", default="master")
    parser.add_argument("--function", default="sharp_768", help="Empty for a single-function model")
    parser.add_argument("--gaussians", type=int, default=2 * 384 * 384)
    parser.add_argument("--changes", required=True, help="Exact quantization, modifications, and fine-tuning details")
    args = parser.parse_args()
    if not all((args.model / name).is_file() for name in ("model.mil", "coremldata.bin")):
        parser.error("expected a compiled ML Program .mlmodelc directory")
    if not args.license.is_file():
        parser.error("LICENSE_MODEL was not found")
    if not 1 <= args.gaussians <= 1_179_648:
        parser.error("Gaussian count is outside the supported range")
    if bool(args.hugging_face) != bool(args.modelscope):
        parser.error("provide both model repositories, or omit both when preparing the initial upload")
    if args.model.resolve() in args.output.resolve().parents:
        parser.error("output must be outside the compiled model directory")

    args.output.mkdir(parents=True, exist_ok=False)
    archive = args.output / FILENAME
    try:
        build_archive(args.model, archive)
        metadata = {
            "bytes": archive.stat().st_size,
            "sha256": digest(archive),
            "gaussianCount": args.gaussians,
            "functionName": args.function or None,
            "modifications": args.changes,
            "mirrors": mirrors_for(args),
        }
        (args.output / "ModelRelease.json").write_text(
            json.dumps(metadata, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
        )
        shutil.copyfile(args.license, args.output / "LICENSE_MODEL")
        content = f"""# SHARP 768 Core ML · Group 4

This model is a derivative of SHARP. It is provided for non-commercial research only under the Apple Machine Learning Research Model License.

{ATTRIBUTION}

- Source: https://github.com/apple-aiml-research/ml-sharp
- Changes: {args.changes}
- Input: Float32 RGB `[1,3,768,768]` in sRGB and Float32 `disparity_factor`
- Core ML function: `{args.function or 'default'}`
- Output: {args.gaussians:,} Gaussians, with Float32 mean vectors, singular values, quaternions, colors and opacities
- Download: `{FILENAME}` ({metadata['bytes']:,} bytes)
- SHA-256: `{metadata['sha256']}`

Read the full license in [LICENSE_MODEL](LICENSE_MODEL) and accept the repository access terms before downloading. This project is independent and has no affiliation with or endorsement from Apple.
"""
        cards = {
            "HuggingFace.README.md": "---\nlicense: other\nlicense_name: apple-machine-learning-research-model-license\n"
                                    "license_link: LICENSE_MODEL\ngated: true\n---\n\n",
            "ModelScope.README.md": "",
        }
        for name, front_matter in cards.items():
            (args.output / name).write_text(front_matter + content, encoding="utf-8")
        backup = args.output / "sharp-768-group4-offline.zip"
        with ZipFile(backup, mode="w", compression=ZIP_STORED) as bundle:
            bundle.write(archive, "model.tar")
            bundle.write(args.output / "LICENSE_MODEL", "LICENSE_MODEL")
            bundle.write(args.output / "ModelRelease.json", "ModelRelease.json")
            bundle.write(args.output / "ModelScope.README.md", "MODEL_CARD.md")
    except (OSError, ValueError, tarfile.TarError):
        shutil.rmtree(args.output)
        raise
    print(f"{archive.stat().st_size:,} bytes · SHA-256 {metadata['sha256']}")


if __name__ == "__main__":
    main()
