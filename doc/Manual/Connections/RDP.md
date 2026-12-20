## Connection

### Connection Details

+ __Method__ : For this case, we select
    - freerdp
    - rdesktop

![](images/rdp1.png)

## RDP Settings

![](images/rdp4.png)

!!! note
    Looking for help to finish this

## Disk redirection

New RDP connections show a default disk redirect: your `~/RDP` folder shared
under your user name, truncated to the 8-character RDP share-name limit (the
folder is created on demand with mode `0700`). From the remote desktop it is
available as `\\tsclient\<share>`.

+ __Share Name__: the name under which the remote desktop sees the folder
  (8 characters maximum).
+ __Path__: the local folder to share; choose any folder with the button.

A connection that already has its own disk redirects never gets the default
record on top of them. If you delete the default record, it reappears the
next time the connection editor is opened.

The default record requires a safe home directory and user name. If either is
missing or contains unusual characters (a service account, for example), no
default record is added. The *+* button keeps working when only the user name
is problematic — the new record then uses the share name `share` — but it
also needs a safe home directory for the path, so with an unsafe `HOME` no
records can be added.


