#!/usr/bin/env python3
"""Audit preserved Neumorph source inputs without extracting untrusted archives.

This is a provenance and integrity check, not a claim of bit-for-bit
reproducibility from editable SVGs. The approved inverted dark-left output
is preserved as a binary input because its final editable SVG is unavailable.
"""
from pathlib import Path
from hashlib import sha256
import io
import posixpath
import tarfile
import zipfile

SOURCE_SHA256 = "cd8d2952245f07b586a838e4a86ce5a11ae51ea093a1541f98bba8cfea187c5c"
INPUT_SHA256 = {
    "phinger-cursors-neumorph-svg-sources.zip": "96944e275dd7d3ff81ec5ed45d3e369e50e67f69d73bbc00b227300c57fcaaed",
    "phinger-cursors-neumorph-hyprcursor-src.tar.xz": "c8729761cf69e5b5173753221e2f3f678df94937dcb4ccc727d7b153de05fffb",
    "phinger-cursors-neumorph-scalable.tar.xz": "5065ccb0702955c3a02d45a37ae92ea7dde125f84aeb73ecc90c4379cc71f984",
    "build_neumorph.py": "30a83974c7266ba006cabd90152da75b9d162e31b9f193c8636828f847c1f603",
    "phinger-cursors-neumorph.tar.xz": "5e837ce7f72794c5401810e1b5bb7d07019981a440c377c0c591d5bb5b65dd0b",
    "phinger-neumorph-dark-left-inverted-hybrid.tar.xz": "f69e596047dc08343374691283f35faa292144242dbe8e29019d651afc94ac7d",
}


def check_member_name(name):
    path = Path(name)
    assert not path.is_absolute() and ".." not in path.parts, name


def check_tar(data):
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:xz") as archive:
        names = []
        for member in archive:
            check_member_name(member.name)
            assert not member.islnk(), member.name
            if member.issym():
                assert not member.linkname.startswith("/"), member.name
                target = posixpath.normpath(posixpath.join(
                    posixpath.dirname(member.name), member.linkname))
                assert target != ".." and not target.startswith("../"), member.name
            names.append(member.name)
        assert names, "empty inner tar"
        return names


def run(path):
    assert sha256(path.read_bytes()).hexdigest() == SOURCE_SHA256, path
    with zipfile.ZipFile(path) as preserved:
        names = set(preserved.namelist())
        assert names == set(INPUT_SHA256) | {"SHA256SUMS", "README.txt"}, names
        recorded = preserved.read("SHA256SUMS").decode()
        expected_manifest = "".join(f"{digest}  {name}\n" for name, digest in INPUT_SHA256.items())
        assert recorded == expected_manifest, "embedded SHA256SUMS differs"
        for name, digest in INPUT_SHA256.items():
            check_member_name(name)
            payload = preserved.read(name)
            assert sha256(payload).hexdigest() == digest, name

        with zipfile.ZipFile(io.BytesIO(preserved.read(
                "phinger-cursors-neumorph-svg-sources.zip"))) as artwork:
            for name in artwork.namelist():
                check_member_name(name)
            svg_names = [name for name in artwork.namelist() if name.endswith(".svg")]
            assert len(svg_names) >= 160, len(svg_names)
            assert "phinger-cursors-neumorph-svg/LICENSE" in artwork.namelist()
            assert "phinger-cursors-neumorph-svg/gen_svg.py" in artwork.namelist()

        native = check_tar(preserved.read("phinger-cursors-neumorph-hyprcursor-src.tar.xz"))
        assert any(name.endswith(".svg") for name in native), "no native SVG sources"
        scalable = check_tar(preserved.read("phinger-cursors-neumorph-scalable.tar.xz"))
        assert any(name.endswith("LICENSE") for name in scalable), "no scalable license"
        approved = check_tar(preserved.read("phinger-neumorph-dark-left-inverted-hybrid.tar.xz"))
        assert any(name.endswith("manifest.hl") for name in approved), "no approved hybrid"
    print("PASS: preserved inputs, embedded SHA-256, editable SVGs, licenses, approved binary")


if __name__ == "__main__":
    run(Path("assets/neumorph/sources.zip"))
