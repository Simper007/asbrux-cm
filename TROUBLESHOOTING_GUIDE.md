# AsbruX Connection Manager v1.0.0 - Troubleshooting Guide

## Version 1.0.0 Specific Issues

### Icon System Issues

#### Problem: Icons Not Displaying or Showing as Broken
This is common after upgrading to 1.0.0 due to the restored icon system.

**Solution:**
```bash
# Force icon cache refresh
asbrux-cm --force-icon-rescan

# Clear application icon cache
rm -rf ~/.cache/asbrux-cm/icons/

# Restart with debug output
ASBRU_DEBUG=1 asbrux-cm
```

#### Problem: Icons Don't Match System Theme
The restored icon system should automatically detect system themes.

**Solution:**
```bash
# Check theme detection
ASBRU_DEBUG=1 asbrux-cm --version

# Force system theme refresh
gsettings set org.gnome.desktop.interface icon-theme "$(gsettings get org.gnome.desktop.interface icon-theme)"
```

### Theme System Issues

#### Problem: Connection Tree Text Not Visible in Dark Themes
Version 1.0.0 fixes this issue, but you may need to reset theme cache.

**Solution:**
```bash
# Clear theme cache
rm -f ~/.config/pac/theme_cache

# Reset theme preferences
# In application: Preferences -> Look & Feel -> Reset Theme Settings
```

#### Problem: Theme Changes Don't Apply Immediately
The new theme system should detect changes automatically.

**Solution:**
```bash
# Check theme detection is working
ASBRU_DEBUG=1 asbrux-cm

# Manually trigger theme refresh
# Switch to a different theme and back in system settings
```

#### Problem: The `default` Theme Stays Light on a Dark Desktop
`default` follows the palette reported by GTK. Check what the app sees:

```bash
ASBRU_DEBUG=1 asbrux-cm 2>&1 | grep -i 'system theme'
```

If it reports `light`, enable the dark preference for GTK3:

```bash
# GNOME / COSMIC
gsettings set org.gnome.desktop.interface color-scheme prefer-dark

# Any GTK3 desktop: add to ~/.config/gtk-3.0/settings.ini
[Settings]
gtk-application-prefer-dark-theme=1
```

For a single run, use the GTK3 variant syntax (note the colon):
`GTK_THEME=Adwaita:dark asbrux-cm`.

If the window itself is dark but you want the bundled palette, select **asbru-dark**
in Preferences → Look & Feel.

### Performance Issues

#### Problem: Slow Configuration Import
Version 1.0.0 includes multithreaded import, but large configs may still be slow.

**Solution:**
```bash
# Check configuration file size
ls -lh ~/.config/pac/pac.yml

# Enable progress indication
# Large imports should show progress window automatically

# For very large configs, consider splitting them
```

#### Problem: Application Startup is Slow
**Solution:**
```bash
# Check for dependency issues
asbrux-cm --verbose

# Clear all caches
rm -rf ~/.cache/asbrux-cm/
rm -f ~/.config/pac/theme_cache

# Check for large configuration files
du -sh ~/.config/pac/
```

### Protocol Connection Issues

#### Problem: RDP Connections Fail to Embed
Version 1.0.0 embeds RDP windows through a real `GtkSocket` XID, including under
Wayland via Xwayland. Check the client, the display and the embedding log:

```bash
# Check RDP client availability and version
which xfreerdp rdesktop
xfreerdp /version

# Wayland: embedding needs Xwayland and the X11 GDK backend
echo "WAYLAND_DISPLAY=$WAYLAND_DISPLAY DISPLAY=$DISPLAY GDK_BACKEND=$GDK_BACKEND"
# DISPLAY must be set (for example :0) and GDK_BACKEND should be x11

# Enable RDP debugging
ASBRU_DEBUG=1 asbrux-cm
# Expected in the log:
#   DIAG: Socket XID=<number>
#   DIAG: Embedding ENABLED with XID=<number>
#   RDP_EMBED: xid=<same number> size=<W>x<H>
```

If the XID in `RDP_EMBED` differs from the one in `Socket XID`, the window will
open detached instead of inside the tab. This mismatch was fixed in 1.0.0.

FreeRDP 3.x renamed several switches; saved FreeRDP 2.x options are converted
automatically at launch (`/cert-ignore` → `/cert:ignore`, `-sec-nla` →
`/sec:nla:off`, `/tls-seclevel:` → `/tls:seclevel:`). Only `-fast-path` is
dropped because FreeRDP 3 no longer offers that toggle. Manual test:

```bash
xfreerdp /v:HOST:3389 /cert:ignore /parent-window:<xid>
```

#### Problem: SSH Connections Don't Work
**Solution:**
```bash
# Check SSH client
which ssh
ssh -V

# Test SSH manually
ssh -o ConnectTimeout=5 user@host

# Check SSH key permissions
ls -la ~/.ssh/
```

#### Problem: VNC Connections Fail
**Solution:**
```bash
# Check VNC viewers
which vncviewer tigervnc xtightvnc

# Test VNC viewer
vncviewer -help

# Enable VNC debugging
ASBRU_TEST_VERBOSE=1 asbrux-cm
```

### Dependency Validation Issues

#### Problem: Missing Tool Warnings on Startup
Version 1.0.0 includes dependency validation that warns about missing tools.

**Solution:**
```bash
# Run dependency check
asbrux-cm --verbose

# Install missing tools based on warnings
# For Debian/Ubuntu:
sudo apt install freerdp2-x11 rdesktop tigervnc-viewer openssh-client

# For openSUSE:
sudo zypper install freerdp rdesktop tigervnc openssh
```

## Quick Diagnostic Commands

### System Information
```bash
# Check system compatibility
echo "OS: $(lsb_release -d | cut -f2)"
echo "Desktop: $XDG_CURRENT_DESKTOP"
echo "Display Server: $([ -n "$WAYLAND_DISPLAY" ] && echo "Wayland" || echo "X11")"
echo "GTK3 Available: $(pkg-config --exists gtk+-3.0 && echo "Yes" || echo "No")"
```

### Package Status
```bash
# Verify installation
dpkg -l | grep asbrux-cm
apt-cache policy asbrux-cm

# Check file integrity
dpkg -V asbrux-cm
```

### Application Status
```bash
# Test basic functionality
asbrux-cm --version
asbrux-cm --help

# Check dependencies
ldd /usr/share/asbru/asbrux-cm | grep "not found"
```

## Installation Issues

### Problem: Package Installation Fails

#### Symptom
```
dpkg: dependency problems prevent configuration of asbrux-cm
```

#### Solution
```bash
# Method 1: Fix dependencies
sudo apt update
sudo apt install -f

# Method 2: Force installation (use with caution)
sudo dpkg -i --force-depends asbrux-cm_1.0.0-1_all.deb
sudo apt install -f

# Method 3: Clean and retry
sudo apt autoremove
sudo apt autoclean
sudo dpkg -i asbrux-cm_1.0.0-1_all.deb
```

### Problem: GTK3 Dependencies Missing

#### Symptom
```
Package libgtk3-perl is not available
```

#### Solution
```bash
sudo apt update
sudo apt install libgtk-3-0 libgtk3-perl libgtk3-simplelist-perl

# Enable universe repository if needed
sudo add-apt-repository universe
sudo apt update
```

### Problem: VTE Terminal Library Issues

#### Symptom
```
Can't locate Vte.pm in @INC
```

#### Solution
```bash
# Install VTE 2.91 bindings (GTK3)
sudo apt install gir1.2-vte-2.91 libvte-2.91-0

# Verify installation
perl -MGlib::Object::Introspection -e "print 'VTE OK\n'"
```

## Application Launch Issues

### Problem: Application Won't Start

#### Symptom
```bash
$ asbrux-cm
bash: asbrux-cm: command not found
```

#### Solution
```bash
# Check if binary exists
ls -la /usr/share/asbru/asbrux-cm

# Add to PATH if needed
export PATH="/usr/share/asbru:$PATH"

# Or create symlink
sudo ln -sf /usr/share/asbru/asbrux-cm /usr/local/bin/asbrux-cm

# Update desktop database
sudo update-desktop-database
```

### Problem: Perl Module Errors

#### Symptom
```
Can't locate Gtk3.pm in @INC
```

#### Solution
```bash
# Install missing Perl modules
sudo apt install libgtk3-perl libglib-perl libcairo-perl

# Check Perl module path
perl -V | grep @INC

# Install via CPAN if needed (last resort)
sudo cpan install Gtk3
```

### Problem: Permission Errors

#### Symptom
```
Permission denied: /usr/share/asbru/asbrux-cm
```

#### Solution
```bash
# Fix permissions
sudo chmod +x /usr/share/asbru/asbrux-cm
sudo chown root:root /usr/share/asbru/asbrux-cm

# Check file permissions
ls -la /usr/share/asbru/asbrux-cm

# Reinstall if permissions are corrupted
sudo dpkg --purge asbrux-cm
sudo dpkg -i asbrux-cm_1.0.0-1_all.deb
```

## Display and GUI Issues

### Problem: Application Appears Blank or Corrupted

#### Symptom
- Window opens but shows no content
- Garbled or missing interface elements

#### Solution
```bash
# Method 1: Force X11 backend
export GDK_BACKEND=x11
asbrux-cm

# Method 2: Reset GTK settings
rm -rf ~/.config/gtk-3.0/

# Method 3: Disable hardware acceleration
export GDK_RENDERING=software
asbrux-cm

# Method 4: Check theme compatibility
gsettings set org.gnome.desktop.interface gtk-theme 'Adwaita'
```

### Problem: Wayland Compatibility Issues

#### Symptom
- Window management problems
- Clipboard not working
- File dialogs not appearing

#### Solution
```bash
# Install Wayland portal support
sudo apt install xdg-desktop-portal xdg-desktop-portal-gtk

# For Cosmic desktop
sudo apt install xdg-desktop-portal-cosmic

# Force Wayland backend
export GDK_BACKEND=wayland
asbrux-cm

# Check portal status
systemctl --user status xdg-desktop-portal
```

### Problem: System Tray Not Working

#### Symptom
- No system tray icon appears
- Cannot minimize to tray

#### Solution for Cosmic Desktop
```bash
# Cosmic uses different panel system
# Application automatically falls back to menu bar
# This is expected behavior - no action needed
```

#### Solution for Other Desktops
```bash
# Install system tray support
sudo apt install gnome-shell-extension-appindicator

# For KDE
sudo apt install plasma-workspace

# Check if tray is available
ps aux | grep -i tray
```

## Connection and Protocol Issues

### Problem: SSH Connections Fail

#### Symptom
```
Connection refused or timeout errors
```

#### Solution
```bash
# Check SSH client
which ssh
ssh -V

# Install OpenSSH client if missing
sudo apt install openssh-client

# Test direct SSH connection
ssh -v user@hostname

# Check network connectivity
ping hostname
telnet hostname 22
```

### Problem: Garbled Text from a Windows OpenSSH Host

#### Symptom

After connecting to a Windows host over SSH, the remote banner and command
output may contain one of two different kinds of garbage, and a line with
`C:\WINDOWS\system32\conhost.exe` may appear before the prompt.

* `Ð¾Ð¿ÐµÑ€Ð°Ñ†Ð¸Ñ` — valid UTF-8 text shown as Latin-1 and re-encoded. This was an
  AsbruX bug (fixed in 1.0.0) and is **not** a code page mismatch.
* `��������` or `???????` — the host is sending a legacy OEM code page (CP866,
  CP437, …) while the terminal expects UTF-8.

#### Cause

AsbruX used to add a `:utf8` layer to the byte stream coming from the SSH
client, so UTF-8 output from a host with **Use Unicode UTF-8** enabled was
encoded twice. That is fixed now; UTF-8 hosts need no extra configuration.

Windows OpenSSH can also run the remote shell through the Windows console
(`conhost.exe`), which writes text using the Windows OEM code page (for example
CP866 or CP437). If such a host is used with a UTF-8 terminal, the non-UTF-8
bytes are displayed as garbage. There is no reliable way for AsbruX to detect
the remote code page automatically, because it depends on the Windows host
configuration. The `conhost.exe` line is printed by the Windows side, not by
AsbruX.

#### Solution

**Option A - preferred:** make the Windows host produce UTF-8 output:

1. **Recommended, system-wide (Windows 10/11):**
   - Open *Settings → Time & Language → Language & region → Administrative
     language settings → Change system locale*.
   - Enable **Beta: Use Unicode UTF-8 for worldwide language support**.
   - Reboot the Windows host.

   This changes the OEM code page to 65001 and also fixes the initial
   `Microsoft Windows [Version ...]` banner.

2. **Per `cmd.exe` session (does not fix the first banner):**
   - Add `chcp 65001>nul` to
     `HKCU\Software\Microsoft\Command Processor` → `AutoRun`, or run
     `chcp 65001` immediately after login.

3. **PowerShell:** use PowerShell 7 and add the following to `$PROFILE`:
   ```powershell
   [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
   ```

**Option B - if the Windows host cannot be changed:** open the connection
properties, enable **Use personal settings** in the terminal options and set
**Character encoding** to the code page used by the host (usually `CP866` for
Russian `cmd.exe`, sometimes `CP1251`). `CP866` and `CP1251` are available in
the list since 1.0.0. This makes the legacy output readable, but commands that
switch the host to UTF-8 later will need the setting changed back.

If the first banner line still contains `Ð¾Ð¿ÐµÑ€Ð°Ñ†Ð¸Ñ` after updating AsbruX,
make sure the running build includes the 1.0.0 encoding fix and restart the
application.

Windows OpenSSH also emits Win32-input-mode control sequences (for example
`ESC[?9001h`) at login. AsbruX strips `ESC[?9001h`, `ESC[?9001l` and `ESC[O`
from the displayed stream, so terminals that do not understand them no longer
show fragments such as `^[[O` before the banner. The sequences are still
processed normally until they reach AsbruX's output filter, so the remote shell
and pattern matching are unaffected.

Conhost can additionally echo an early focus report back as literal caret text
(`^[[O` or `^[[I`). This happens only when the focus sequence reaches the
Windows host before it has enabled Win32 input mode, so it is a race and may
appear on some connections and not on others. AsbruX strips those caret copies
during the session prelude only; the same text in later output (for example from
`cat -v`) is left untouched. The prelude ends at the first visible text, at the
Win32 marker (`ESC[?9001h`/`ESC[?9001l`) or after 64 KiB of output, whichever
comes first. The byte limit is measured before each read, so the size of the
first read does not affect the cleanup; only reads that begin after the prelude
are left untouched.

If the `conhost.exe` line is unwanted, change the Windows OpenSSH default shell
to `cmd.exe` or `powershell.exe` and remove custom shell wrappers that start
`conhost.exe` explicitly.

#### Note About the Post-Quantum Warning

The message below is printed by the local OpenSSH client, not by AsbruX:
```
** WARNING: connection is not using a post-quantum key exchange algorithm.
```
It is harmless. On OpenSSH 10.0 and newer it can be disabled with the client
option `-o WarnWeakCrypto=no` (add it to the SSH options of the connection).

### Problem: RDP Connections Not Working

#### Symptom
```
RDP client not found or connection fails
```

#### Solution
```bash
# Install RDP client for Wayland
sudo apt install freerdp2-wayland

# For X11 systems
sudo apt install freerdp2-x11 rdesktop

# Test RDP client directly
xfreerdp /v:hostname /u:username

# Check available RDP clients
which xfreerdp rdesktop
```

### Problem: VNC Connections Fail

#### Symptom
```
VNC viewer not available
```

#### Solution
```bash
# Install VNC viewer
sudo apt install tigervnc-viewer

# Alternative viewers
sudo apt install xtightvncviewer vinagre

# Test VNC connection
vncviewer hostname:5901
```

## Configuration and Data Issues

### Problem: Configuration Migration Fails

#### Symptom
- Settings not preserved from v6.x
- Connection list empty after upgrade

#### Solution
```bash
# Check configuration directory
ls -la ~/.config/asbru/

# Backup current config
cp -r ~/.config/asbru/ ~/.config/asbru.backup

# Force configuration migration
asbrux-cm --migrate-config

# Manual migration if needed
cp ~/.config/pac/ ~/.config/asbru/ 2>/dev/null || true
```

### Problem: Encrypted Passwords Not Working

#### Symptom
- Cannot decrypt saved passwords
- Authentication failures

#### Solution
```bash
# Run encryption migration utility
/usr/share/asbru/utils/migrate_encryption.pl

# Check crypto modules
perl -MCrypt::Cipher::AES -e "print 'AES OK\n'"
perl -MCrypt::PBKDF2 -e "print 'PBKDF2 OK\n'"

# Install missing crypto modules
sudo apt install libcrypt-cipher-aes-perl libcrypt-pbkdf2-perl
```

### Problem: Keyring Integration Issues

#### Symptom
- Cannot access system keyring
- Password storage errors

#### Solution
```bash
# For GNOME keyring
sudo apt install gnome-keyring libsecret-1-0

# For KDE wallet
sudo apt install kwalletmanager

# Check keyring status
systemctl --user status gnome-keyring-daemon

# Test keyring access
secret-tool store --label="test" service test username test
secret-tool lookup service test username test
```

## Performance Issues

### Problem: Slow Startup

#### Symptom
- Application takes long time to start
- High CPU usage during startup

#### Solution
```bash
# Check system resources
free -h
df -h

# Profile startup time
time asbrux-cm --version

# Clear cache
rm -rf ~/.cache/asbru/

# Disable unnecessary features
# Edit ~/.config/asbru/asbru.yml and disable:
# - statistics collection
# - automatic updates
# - theme detection
```

### Problem: High Memory Usage

#### Symptom
- Excessive RAM consumption
- System becomes slow

#### Solution
```bash
# Monitor memory usage
ps aux | grep asbrux-cm
top -p $(pgrep asbrux-cm)

# Reduce memory usage
# In application preferences:
# - Reduce connection history
# - Disable screenshots
# - Limit concurrent connections

# Check for memory leaks
valgrind --tool=memcheck asbrux-cm
```

## Desktop Environment Specific Issues

### Cosmic Desktop

#### Problem: Panel Integration Not Working
```bash
# Check Cosmic version
cosmic-panel --version

# Restart panel
systemctl --user restart cosmic-panel

# Use fallback menu integration
# This is automatic - no action needed
```

### GNOME/Wayland

#### Problem: File Dialogs Not Appearing
```bash
# Install portal backend
sudo apt install xdg-desktop-portal-gnome

# Restart portal service
systemctl --user restart xdg-desktop-portal
```

### KDE Plasma

#### Problem: Theme Integration Issues
```bash
# Install Qt/GTK theme bridge
sudo apt install kde-config-gtk-style

# Configure GTK themes in KDE
systemsettings5
```

## Network and Firewall Issues

### Problem: Connection Blocked by Firewall

#### Symptom
- Connections timeout
- "Connection refused" errors

#### Solution
```bash
# Check firewall status
sudo ufw status

# Allow SSH port
sudo ufw allow 22

# Allow RDP port
sudo ufw allow 3389

# Allow VNC ports
sudo ufw allow 5900:5910/tcp

# Check iptables rules
sudo iptables -L
```

### Problem: DNS Resolution Issues

#### Symptom
- Cannot connect to hostnames
- IP addresses work but hostnames don't

#### Solution
```bash
# Test DNS resolution
nslookup hostname
dig hostname

# Check DNS configuration
cat /etc/resolv.conf

# Flush DNS cache
sudo systemd-resolve --flush-caches

# Use alternative DNS
echo "nameserver 8.8.8.8" | sudo tee -a /etc/resolv.conf
```

## Advanced Troubleshooting

### Debug Mode

#### Enable Debug Output
```bash
# Set debug environment
export ASBRU_DEBUG=1
export GTK_DEBUG=interactive

# Run with verbose output
asbrux-cm --debug 2>&1 | tee debug.log
```

#### Analyze Debug Log
```bash
# Check for common errors
grep -i error debug.log
grep -i warning debug.log
grep -i fail debug.log

# Check module loading
grep -i "loading\|module" debug.log
```

### System Compatibility Check

#### Create Compatibility Report
```bash
#!/bin/bash
echo "=== AsbruX CM Compatibility Report ===" > compatibility_report.txt
echo "Date: $(date)" >> compatibility_report.txt
echo "" >> compatibility_report.txt

echo "System Information:" >> compatibility_report.txt
lsb_release -a >> compatibility_report.txt
uname -a >> compatibility_report.txt
echo "" >> compatibility_report.txt

echo "Desktop Environment:" >> compatibility_report.txt
echo "XDG_CURRENT_DESKTOP: $XDG_CURRENT_DESKTOP" >> compatibility_report.txt
echo "WAYLAND_DISPLAY: $WAYLAND_DISPLAY" >> compatibility_report.txt
echo "DISPLAY: $DISPLAY" >> compatibility_report.txt
echo "" >> compatibility_report.txt

echo "GTK Information:" >> compatibility_report.txt
pkg-config --modversion gtk+-3.0 2>/dev/null >> compatibility_report.txt || echo "GTK3 not found" >> compatibility_report.txt
echo "" >> compatibility_report.txt

echo "Package Status:" >> compatibility_report.txt
dpkg -l | grep asbrux-cm >> compatibility_report.txt
echo "" >> compatibility_report.txt

echo "Dependencies:" >> compatibility_report.txt
ldd /usr/share/asbru/asbrux-cm >> compatibility_report.txt 2>&1

cat compatibility_report.txt
```

### Recovery Procedures

#### Complete Reset
```bash
# Backup current configuration
mkdir -p ~/asbru-backup
cp -r ~/.config/asbru/ ~/asbru-backup/ 2>/dev/null || true

# Remove application
sudo apt purge asbrux-cm

# Clean configuration
rm -rf ~/.config/asbru/
rm -rf ~/.local/share/asbru/
rm -rf ~/.cache/asbru/

# Reinstall
sudo dpkg -i asbrux-cm_1.0.0-1_all.deb
sudo apt install -f

# Restore configuration if needed
cp -r ~/asbru-backup/asbru/ ~/.config/ 2>/dev/null || true
```

## Getting Help

### Before Reporting Issues

1. Check this troubleshooting guide
2. Search existing GitHub issues
3. Run compatibility check script
4. Collect debug logs

### Information to Include in Bug Reports

```bash
# System information
lsb_release -a
uname -a
echo $XDG_CURRENT_DESKTOP

# Package information
dpkg -l | grep asbrux-cm
apt-cache policy asbrux-cm

# Error logs
asbrux-cm --debug 2>&1 | tail -50

# Dependency check
ldd /usr/share/asbru/asbrux-cm | grep "not found"
```

### Contact Information

- **Fork issues (primary support)**: https://github.com/Simper007/asbrux-cm/issues
- **Upstream project (historical reference)**: https://github.com/asbru-cm/asbru-cm
- **Upstream documentation**: https://www.asbru-cm.net/

---

This troubleshooting guide covers the most common issues encountered with
AsbruX Connection Manager 1.0.0. For additional help, please open an issue in
the fork repository.