# How do I upgrade or downgrade AsbruX Connection Manager ?

!!! note "Historical upstream instructions"
    The version numbers and package examples below come from the original
    Ásbrú Connection Manager project history. This independent fork starts its
    own versioning at **1.0.0** and uses the `asbrux-cm` package name. Upgrade
    your fork installation with your distribution's normal package tools.

## Software

### Official packages

If you installed AsbruX Connection Manager from our packages prepared for most of the popular distributions, you simply need to upgrade or downgrade the package according to the procedure of your favorite distribution.

For Debian-based distributions, it would typically be:

```
sudo apt-get update
sudo apt-get install --only-upgrade asbrux-cm
```

to downgrade to a specific version:

```
sudo apt-get install asbrux-cm=6.1.2
```

to list all past versions available for your distribution, you can typically use:

```
apt-cache madison asbrux-cm
```

For Fedora-based distributions, it would typically be:

```
sudo dnf update asbrux-cm -y
```

to downgrade to a specific version:

```
sudo dnf install asbrux-cm-6.0.4-1.fc31
```

to list all past versions available for your distribution, you can typically use:

```
dnf --showduplicate list asbrux-cm
```

### Manually from sources

If you installed AsbruX Connection Manager manually from our git repository, you will need to pull the desired versions to your local copy.

Here is an example to upgrade to version 6.2:

```
$ cd /path/to/asbrux-cm
$ git fetch --tags
$ git checkout 6.2.0
```

To downgrade to a previous version:

```
$ git checkout 6.1.1
```

To get back to latest version (that might not be released):

```
$ git checkout master
```

## Configuration file

Even if we believe we did everything to avoid data loss, we cannot guarantee the upgrade/downgrade process is 100% safe so before proceeding with any major changes, please make a safe backup copy of your configuration directory (that is by default ```~/.config/asbru```).

### Upgrade/downgrade of configuation file

At startup, **AsbruX Connection Manager** is proceeding with the necessary steps to upgrade your configuration, and, to some extent, downgrade, files to the currently running version.

### File rename

Please note that some configuration files have been renamed in version 6.2 ; the main directory is now ```~/.config/asbru``` (instead of ```~/.config/pac```).  Files inside the directory have also be renamed (as an example: ```pac.yml``` is now ```asbru.yml```)

Again, at startup, **AsbruX Connection Manager** will make the necessary changes automatically; a warning message will give you the opportunity to think twice about it:

![Upgrade warning](images/upgrade1.png)

As stated in the message, to minimize risks of data loss, during the upgrade process, a safe copy of your existing configuration will be done to ```~/.config/pac.old```.

### Specific configuration

When starting an old version (6.0 or higher), you can use the option ```--config-dir``` to start with a specific configuration directory (instead of the default one).  Which means you can start from any backup copy, as an example:

```
asbrux-cm --config-dir ~/.config/pac.old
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
