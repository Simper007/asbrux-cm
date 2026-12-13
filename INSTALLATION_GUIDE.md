# AsbruX Connection Manager 1.0.0 - Installation Guide

## Overview

This guide provides detailed installation instructions for AsbruX Connection Manager
(AsbruX-CM) 1.0.0, the first release of the rebranded modernization fork. The
application uses GTK3 and runs on modern Linux distributions; Wayland sessions
are supported through XWayland for terminal and RDP window embedding.

## System Requirements

### Minimum Requirements
- **Operating System**: PopOS 24.04 LTS (primary target) or compatible Ubuntu-based distribution
- **Desktop Environment**: Cosmic (recommended), GNOME, KDE, or other modern DE
- **Display Server**: Wayland (recommended) or X11
- **Architecture**: Any (amd64, arm64, etc.)
- **RAM**: 512 MB minimum, 1 GB recommended
- **Storage**: 50 MB for application, 100 MB recommended for dependencies

### Recommended Requirements
- **Operating System**: PopOS 24.04 LTS with latest updates
- **Desktop Environment**: Cosmic desktop for optimal integration
- **Display Server**: X11, or Wayland through XWayland
- **GTK Version**: GTK3
- **VTE Version**: 2.91

## Pre-Installation Checklist

### 1. Update System
```bash
sudo apt update && sudo apt upgrade -y
```

### 2. Install Required Dependencies
```bash
# Core dependencies (automatically handled by package manager)
sudo apt install perl libgtk3-perl libvte-2.91-0 xdg-desktop-portal

# Optional but recommended
sudo apt install keepassxc freerdp2-wayland tigervnc-viewer
```

### 3. Check GTK and Display Server
```bash
# Verify GTK3 is available
pkg-config --exists gtk+-3.0 && echo "GTK3 available" || echo "GTK3 not found"

# Check Wayland support
echo $WAYLAND_DISPLAY && echo "Wayland active (XWayland used for embedding)" || echo "X11 mode"
```

## Installation Methods

### Method 1: DEB Package Installation (Recommended)

#### Download Package
```bash
# Download the DEB package
wget https://github.com/Simper007/asbrux-cm/releases/download/v1.0.0/asbrux-cm_1.0.0-1_all.deb
```

#### Install Package
```bash
# Install the package
sudo dpkg -i asbrux-cm_1.0.0-1_all.deb

# Fix any dependency issues
sudo apt-get install -f
```

#### Verify Installation
```bash
# Check if package is installed
dpkg -l | grep asbrux-cm

# Test application launch
asbrux-cm --version
```

### Method 2: Manual Installation from Source

#### Prerequisites
```bash
sudo apt install build-essential debhelper devscripts lintian
sudo apt install libgtk-3-dev libadwaita-1-dev libvte-2.91-dev
```

#### Build and Install
```bash
# Clone repository
git clone https://github.com/Simper007/asbrux-cm.git
cd asbrux-cm

# Build package
./build_production.sh

# Install generated package
sudo dpkg -i asbrux-cm_1.0.0-1_all.deb
sudo apt-get install -f
```

### Method 3: Build AppImage (Optional)

Requires either Docker or Podman. The script auto-detects which is available.

```bash
# Install a container engine (choose ONE)
sudo apt-get update
sudo apt-get install -y podman           # Simpler, rootless capable
# OR for Docker:
# (See https://docs.docker.com/engine/install/ for distribution specific instructions)

# Clone and build
git clone https://github.com/Simper007/asbrux-cm.git
cd asbrux-cm
bash dist/appimage/make_appimage.sh
ls dist/release/AsbruX-CM*.AppImage
```

Force Podman if both engines installed:
```bash
ENGINE=podman bash dist/appimage/make_appimage.sh
```

## Post-Installation Configuration

### 1. Desktop Integration
The application should automatically appear in your application menu. If not:

```bash
# Update desktop database
sudo update-desktop-database

# Refresh application cache
sudo gtk-update-icon-cache /usr/share/icons/hicolor/
```

### 2. First Launch
```bash
# Launch from command line
asbrux-cm

# Or launch from application menu
# Look for "AsbruX Connection Manager" in Network/Internet category
```

### 3. Configuration Migration
If upgrading from v6.x:
- Configuration files are automatically migrated
- Existing connections are preserved
- Encrypted passwords are updated to use modern encryption

## Troubleshooting

### Common Issues and Solutions

#### Issue: Package Installation Fails
```bash
# Error: Dependency conflicts
Solution:
sudo apt update
sudo apt install -f
sudo dpkg --configure -a
```

#### Issue: Application Won't Start
```bash
# Check for missing dependencies
perl -c /usr/share/asbru/asbrux-cm

# Check GTK version compatibility
export GTK_DEBUG=interactive
asbrux-cm
```

#### Issue: Display Issues on Wayland
```bash
# Force X11 mode if needed
export GDK_BACKEND=x11
asbrux-cm

# On Wayland, the application uses XWayland automatically for embedding
asbrux-cm
```

#### Issue: Terminal Emulation Problems
```bash
# Check VTE version
pkg-config --modversion vte-2.91

# Install additional VTE support
sudo apt install gir1.2-vte-2.91 libvte-2.91-0
```

#### Issue: System Tray Not Working (Cosmic)
```bash
# Cosmic desktop uses different panel system
# Application will fall back to menu bar integration
# No action needed - this is expected behavior
```

### Compatibility Issues

#### PopOS 22.04 and Earlier
- GTK3 and VTE 2.91 are required
- Install the runtime packages:
```bash
sudo apt install libgtk3-perl libgtk3-simplelist-perl libvte-2.91-0
```

#### Other Ubuntu Distributions
- Ensure universe repository is enabled:
```bash
sudo add-apt-repository universe
sudo apt update
```

#### Fedora/RHEL Systems
- Convert DEB to RPM or build from source
- Install equivalent dependencies:
```bash
sudo dnf install perl-Gtk3 perl-Vte
```

## Uninstallation

### Remove Package
```bash
# Remove application
sudo apt remove asbrux-cm

# Remove configuration (optional)
rm -rf ~/.config/asbru/

# Remove dependencies (if not used by other packages)
sudo apt autoremove
```

### Clean Uninstall
```bash
# Complete removal including configuration
sudo apt purge asbrux-cm
rm -rf ~/.config/asbru/
rm -rf ~/.local/share/asbru/
```

## Advanced Configuration

### Environment Variables
```bash
# Force GTK version
export GTK_VERSION=4  # or 3 for fallback

# Enable debug mode
export ASBRU_DEBUG=1

# Custom configuration directory
export ASBRU_CFG=/path/to/custom/config
```

### Desktop Environment Specific

#### Cosmic Desktop
- Native panel integration (when available)
- Workspace-aware window management
- Automatic theme synchronization

#### GNOME/Wayland
- Portal-based file dialogs
- Proper clipboard integration
- Screen sharing support

#### KDE Plasma
- System tray integration
- KWallet support (optional)
- Plasma theme compatibility

## Security Considerations

### Modern Encryption
- AsbruX-CM 1.0.0 uses AES-256-GCM encryption
- PBKDF2 key derivation
- Secure password storage

### Wayland Notes
- The application runs through XWayland for terminal and RDP embedding
- Secure clipboard handling
- Native GTK4 is not used in this release

### Network Security
- Updated SSL/TLS implementations
- Modern certificate validation
- Enhanced audit logging

## Performance Optimization

### Memory Usage
- GTK3-based rendering keeps resource usage predictable
- Lazy loading of optional integrations
- Cached icon and theme lookups

### Startup Time
- Optimized dependency loading
- Faster configuration parsing
- Improved theme detection

## Support and Resources

### Documentation
- User Manual: Available in application Help menu
- Project repository: https://github.com/Simper007/asbrux-cm
- Upstream documentation: https://docs.asbru-cm.net/

### Community Support
- GitHub Issues: https://github.com/Simper007/asbrux-cm/issues
- Upstream forum: https://community.asbru-cm.net/

## Version Information

- **Version**: 1.0.0-1
- **Release Date**: December 2026
- **Compatibility**: Modern Linux distributions with GTK3 and VTE 2.91
- **Architecture**: All (architecture independent)

## Changelog Highlights

### New in v1.0.0
- Rebranded as AsbruX Connection Manager (AsbruX-CM)
- New package and command name: `asbrux-cm`
- Updated desktop entry, icon, man page and AppStream metadata
- Russian localization fixes from the 7.1 development line
- Preserved historical copyright notices under GPL-3.0

### Compatibility
- Configuration directory remains `~/.config/asbru`
- `ASBRU_*` environment variables remain unchanged
- Existing connection files and migration paths continue to work

### AI Assistance Disclosure
Parts of this modernization were prepared with AI assistance. All changes are
documented and tested on GTK3/X11 and Wayland through XWayland.

---

For additional help or questions, please refer to the project repository.