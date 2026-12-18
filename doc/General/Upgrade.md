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

The installed command is `asbrux-cm` and the configuration directory
`~/.config/asbru` is shared with the original project, so an existing upstream
6.4.1 profile continues to work with this fork without migration.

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

Even if we believe we did everything to avoid data loss, we cannot guarantee the upgrade/downgrade process is 100% safe so before proceeding with any major changes, please make a safe backup copy of your configuration directory (that is by default ```~/.config/asbru```).

### Upgrade/downgrade of configuation file

At startup, **AsbruX Connection Manager** is proceeding with the necessary steps to upgrade your configuration, and, to some extent, downgrade, files to the currently running version.

### File rename (upstream history)

Historical note about the original project: in upstream version 6.2 some
configuration files were renamed; the main directory became
```~/.config/asbru``` (instead of the old ```~/.config/pac```), and files
inside the directory were renamed as well (as an example: ```pac.yml```
became ```asbru.yml```). This fork keeps the ```~/.config/asbru``` layout,
so no further migration is needed.

At that time the application made the necessary changes automatically and, to
minimize risks of data loss, kept a safe copy of the previous configuration
(the upstream screenshots below show the original warnings).

![Upgrade warning](images/upgrade1.png)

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
