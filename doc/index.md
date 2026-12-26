# AsbruX Connection Manager Documentation

[<img src="https://github.com/Simper007/asbrux-cm/blob/master/res/asbru-logo-text-400.png?raw=true" align="right" width="200" height="200" />](https://github.com/Simper007/asbrux-cm)

**AsbruX Connection Manager** is a user interface that helps organizing remote
terminal sessions and automating repetitive tasks.

> Note: AsbruX Connection Manager (AsbruX-CM) is an independent fork of
> [Ásbrú Connection Manager](https://github.com/asbru-cm/asbru-cm). The target
> platform of this fork is **Alt Linux 11.4 with KDE Plasma**; the application
> is GTK 3 based (VTE 2.91 terminal widget) and runs through XWayland on Wayland
> sessions. GTK 4 is not used and not supported.

<img src="https://raw.githubusercontent.com/Simper007/asbrux-cm/master/screenshots/main-light.png" alt="Main window with the connection tree and the welcome panel" width="720" />
<img src="https://raw.githubusercontent.com/Simper007/asbrux-cm/master/screenshots/main-dark.png" alt="Main window with the asbru-dark theme" width="720" />

### Features

- Simple GUI to manage/launch connections to remote machines
- Scripting possibilities, 'ala' SecureCRT
- Configurable pre or post connection local commands execution
- Configurable list of macros (commands) to execute locally when connected or to send to connected client
- Configurable list of conditional executions on connected machine via 'Expect':
    - forget about SSH certificates
    - chain multiple SSH connections
    - automate tunnels creation
    - with line-send delay capabilities
- [KeePass](https://keepass.info/) database file (.kdbx) integration
- Ability to connect to machines through a proxy server
- Cluster connections
- Tabbed/Windowed terminals
- Wake On LAN capabilities
- Local and global variables, eg.: write down a password once, use it ANY where, centralizing its modification for faster changes! use them for:
    - password vault
    - reusing connection strings
- Themes including a full-window dark theme; the default theme follows the
  system palette and goes dark only when the active GTK theme provides a
  dark variant, staying consistently light otherwise
- Interface language selection with Russian and Italian translations
- Tray icon for 'right button' quick launching of managed connections. Screenshots and statistics.
- DEB, RPM and AppImage packages available

### Frequently Asked Questions

- Why did you call that project "AsbruX" ?

    The name builds on **Ásbrú**, which in Norse mythology refers to a burning rainbow bridge that connects Midgard (Earth) and Asgard, the realm of the gods. The "X" marks this independent fork while keeping the original heritage.

- Is this a fork of PAC (Perl Auto Connector) Manager ?

    Yes.
  
    As [David Torrejon Vaquerizas](https://github.com/perseo22), the author of PAC Manager, could not find time, for some reasons that we respect, to continue the work on his project and was not open for external contributions ([see this](https://github.com/perseo22/pacmanager/issues/57)), a fork was needed to ensure the future and give the opportunity to the community to take over.

More questions can be found on the [dedicated project wiki page](https://github.com/asbru-cm/asbru-cm/wiki/Frequently-Asked-Questions).

### License

AsbruX Connection Manager is licensed under the GNU General Public License version 3 or later <http://www.gnu.org/licenses/gpl-3.0.html>. A full copy of the license can be found in the [LICENSE](https://github.com/Simper007/asbrux-cm/blob/master/LICENSE) file; the copyright holders are listed in the [COPYRIGHT](https://github.com/Simper007/asbrux-cm/blob/master/COPYRIGHT) file.

### Packages

DEB, RPM and AppImage builds for this fork are published on
[GitHub Releases](https://github.com/Simper007/asbrux-cm/releases).
The original Ásbrú project used the community package repositories listed in
the historical installation notes.
