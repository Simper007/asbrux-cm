#!/bin/bash

PRODUCT=${PRODUCT:-asbrux-cm}

# Check build environment for required dependencies
echo "Checking build environment for dependencies..."

# Check for GTK3 development packages
if pkg-config --exists gtk+-3.0; then
    echo "✓ GTK3 development packages found"
    export GTK3_AVAILABLE=1
else
    echo "⚠ GTK3 development packages not found"
    export GTK3_AVAILABLE=0
fi

# Check for Wayland development support
if pkg-config --exists wayland-client; then
    echo "✓ Wayland development support found"
    export WAYLAND_AVAILABLE=1
else
    echo "⚠ Wayland development support not found"
    export WAYLAND_AVAILABLE=0
fi

# Check for Adwaita library
if pkg-config --exists libadwaita-1; then
    echo "✓ Adwaita library found"
    export ADWAITA_AVAILABLE=1
else
    echo "⚠ Adwaita library not found"
    export ADWAITA_AVAILABLE=0
fi

if [ -z "$TRAVIS_TAG" ]; then
  eval "$(egrep -o 'APPVERSION.*=.*' lib/PACUtils.pm | tr -d '[:space:]')"
  export VERSION=$APPVERSION~$(date +"%s");
  echo "No Travis Tag set. We are using a timestamp in seconds: ${VERSION}"
else
  export VERSION=$TRAVIS_TAG
  echo "Our version will be the tag ${VERSION}"
fi

cp -r dist/${PACKAGE}/* .

if [ "${SCRIPT}" == "make_debian.sh" ]; then
  mkdir build
  ./make_debian.sh
  cp *.{deb,tar.xz,dsc,build,changes} build/
else
  git clone https://github.com/packpack/packpack.git packpack
  ./packpack/packpack
fi

if [ "${PACKAGE}" == "deb" ] && [ "${REPACK_DEB}" == "yes" ] ; then
  DEBFILE=${PRODUCT}_${VERSION}-1_all.deb
  DEBFILE_OLD=$(basename ${DEBFILE} .deb).deb.old
  echo "Repacking debian file [${DEBFILE}] to have XY format."
  pushd build
  mv ${DEBFILE} ${DEBFILE_OLD}
  dpkg-deb -x ${DEBFILE_OLD} tmp
  dpkg-deb -e ${DEBFILE_OLD} tmp/DEBIAN
  dpkg-deb -b tmp ${DEBFILE}
  rm -rf tmp
  popd
fi

# Validate package dependencies if lintian is available
if command -v lintian >/dev/null 2>&1 && [ -f "build/${PRODUCT}_${VERSION}-1_all.deb" ]; then
    echo "Running lintian checks on generated package..."
    lintian build/${PRODUCT}_${VERSION}-1_all.deb || echo "⚠ Lintian found issues (non-fatal)"
fi

echo "Build completed. Package features:"
echo "  GTK3 Support: ${GTK3_AVAILABLE:-0}"
echo "  Wayland/XWayland Support: ${WAYLAND_AVAILABLE:-0}"
echo "  Adwaita Support: ${ADWAITA_AVAILABLE:-0}"

