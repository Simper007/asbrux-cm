#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# Build an RPM from the current tree using dist/rpm/asbru.spec
# Output ends up under ./rpm-out

spec="dist/rpm/asbru.spec"
if [[ ! -f "$spec" ]]; then
  echo "Spec not found: $spec" >&2
  exit 1
fi

version=$(grep "our \$APPVERSION" lib/PACUtils.pm | sed "s/.*'\(.*\)'.*/\1/")
version=${version:-1.0.0}
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

echo "Version: $version"

# Create source tarball layout
mkdir -p "$workdir/asbrux-cm-$version"
rsync -a --exclude '.git' --exclude 'rpm-out' --exclude 'dist/appimage/build' ./ "$workdir/asbrux-cm-$version/"

pushd "$workdir" >/dev/null
tar -caf "asbrux-cm-$version.tar.gz" "asbrux-cm-$version"
popd >/dev/null

# RPM build root
rpmtop="$workdir/rpmbuild"
mkdir -p "$rpmtop/BUILD" "$rpmtop/RPMS" "$rpmtop/SOURCES" "$rpmtop/SPECS" "$rpmtop/SRPMS"
cp -a "$workdir/asbrux-cm-$version.tar.gz" "$rpmtop/SOURCES/"
cp -a "$spec" "$rpmtop/SPECS/"

echo "Building RPM..."
rpmbuild \
  --define "_topdir $rpmtop" \
  --define "_version $version" \
  -ba "$rpmtop/SPECS/$(basename "$spec")"

mkdir -p rpm-out
find "$rpmtop/RPMS" -type f -name '*.rpm' -exec cp -a {} rpm-out/ \;
find "$rpmtop/SRPMS" -type f -name '*.src.rpm' -exec cp -a {} rpm-out/ \;

echo "RPM artifacts in ./rpm-out:" && ls -1 rpm-out
