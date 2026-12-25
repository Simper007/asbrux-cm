# How do I upgrade or downgrade AsbruX Connection Manager ?

!!! note "Historical upstream instructions"
    The version numbers and package examples below come from the original
    Ásbrú Connection Manager project history. This independent fork starts its
    own versioning at **1.0.0** and uses the `asbrux-cm` package name. Upgrade
    your fork installation with your distribution's normal package tools.

## Software

### Packages of the fork

Version **1.0.0** is the first release of this fork, so upgrade and downgrade
only become relevant once the next release appears. The packages are published
on [GitHub Releases](https://github.com/Simper007/asbrux-cm/releases):

- Debian / Ubuntu:

```
sudo apt install ./asbrux-cm_<version>_all.deb
```

- RPM-based distributions, including Alt Linux 11.4 (the target platform):

```
sudo dnf install ./asbrux-cm-<version>-1.noarch.rpm
```

- Any distribution (portable): replace the previous `AsbruX-CM.AppImage`.

The installed command is `asbrux-cm`. Since 1.0.1 the configuration
directory is `~/.config/asbrux-cm`: the fork no longer shares
`~/.config/asbru` with the original project (see "Config directory
split (1.0.1)" below). An existing upstream 6.4.1 profile stays in
place; on first start this fork offers to copy it into the new
directory.

### Manually from sources

If you installed AsbruX Connection Manager manually from the git repository,
pull the desired version to your local copy. Here is an example to switch to
the first release:

```
$ cd /path/to/asbrux-cm
$ git fetch --tags
$ git checkout v1.0.0
```

To get back to the latest development version:

```
$ git checkout master
```

## Configuration file

Even if we believe we did everything to avoid data loss, we cannot guarantee the upgrade/downgrade process is 100% safe so before proceeding with any major changes, please make a safe backup copy of your configuration directory (that is by default ```~/.config/asbrux-cm```).

### Upgrade/downgrade of configuation file

At startup, **AsbruX Connection Manager** is proceeding with the necessary steps to upgrade your configuration, and, to some extent, downgrade, files to the currently running version.

### File rename (upstream history)

Historical note about the original project: in upstream version 6.2 some
configuration files were renamed; the main directory became
```~/.config/asbru``` (instead of the old ```~/.config/pac```), and files
inside the directory were renamed as well (as an example: ```pac.yml```
became ```asbru.yml```). This fork kept the ```~/.config/asbru``` layout
and the file names until 1.0.1; the file names are still unchanged, but
the default directory moved to ```~/.config/asbrux-cm``` (see "Config
directory split (1.0.1)" below).

At that time the application made the necessary changes automatically and, to
minimize risks of data loss, kept a safe copy of the previous configuration
(the upstream screenshots below show the original warnings).

![Upgrade warning](images/upgrade1.png)

### Config directory split (1.0.1)

Since version **1.0.1** the fork stores its configuration in
```~/.config/asbrux-cm``` and no longer shares ```~/.config/asbru```
with the original Ásbrú Connection Manager project. The reason: upstream
6.4.1 encrypts passwords with a different cipher than this fork, so a
shared directory lets upstream read the fork's encrypted secrets as
garbage and overwrite them when it saves the profile.

On first start after the update:

- If ```~/.config/asbru``` contains a pre-split profile (```asbru.yml```
  or ```asbru.nfreeze```) and ```~/.config/asbrux-cm``` is still empty,
  a dialog offers to **copy** the old profile into the new directory.
- The old directory is only read: it is never moved, modified or
  deleted, so an upstream asbru-cm installation keeps its own profile.
- The copy preserves file permissions, and encrypted secrets stay
  readable by the fork (the ```PACCryptoCompat``` layer handles them).
- Declining the dialog — or passing ```--fresh-profile``` (or setting
  ```ASBRU_MIGRATE=0```) — starts with a clean profile; the old
  directory is left untouched either way.
- An explicit ```--config-dir``` / ```ASBRU_CFG``` also skips the
  dialog entirely.

Known limitation: the interface language is selected before the
migration runs, so the very first start after migrating uses the system
locale; from the second start on, the migrated profile's saved language
applies.

### Parallel operation with upstream (1.0.2)

Since version **1.0.2** AsbruX owns its own D-Bus application id
(```org.asbrux-cm.main```) instead of sharing ```org.asbru-cm.main```
with upstream asbru-cm, so both programs can run at the same time.

When upgrading from 1.0.1 or older: AsbruX 1.0.1 and earlier and
AsbruX 1.0.2 use different D-Bus ids and therefore do not detect each
other while both run. Quit any running AsbruX 1.0.1 or older before
starting 1.0.2 — otherwise two copies would write the same profile
directory.

### Specific configuration

When starting an old version (6.0 or higher), you can use the option ```--config-dir``` to start with a specific configuration directory (instead of the default one).  Which means you can start from any backup copy, as an example:

```
asbrux-cm --config-dir /path/to/config-backup
```

### Downgrade

When starting an old version (6.1.x), AsbruX will propose to downgrade your migrated configuration:

![Downgrade warning](images/upgrade2.png)

Please note that, as for the upgrade, a copy of your existing configuration will be done before processing with the downgrade.

If you don't want to downgrade your files, you will be offered to create a new configuration directory:

![Downgrade warning](images/upgrade3.png)

### Migration scripts

Upgrade and downgrade scripts are available in the ```utils``` directory, the last versions are:

- Upgrade script: [pac2asbru.pl](https://github.com/Simper007/asbrux-cm/blob/master/utils/pac2asbru.pl)
- Downgrade script: [asbru2pac.pl](https://github.com/Simper007/asbrux-cm/blob/master/utils/asbru2pac.pl)

These scripts migrate the historical ```~/.config/pac``` profile and are
unchanged by the 1.0.1 config-dir split. Since 1.0.1 the startup
auto-migration of a ```~/.config/pac``` profile only runs when the
configuration directory is the fork default (```~/.config/asbrux-cm```);
with an explicit ```--config-dir``` / ```ASBRU_CFG``` use the manual
script.
