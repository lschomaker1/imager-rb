# imager-rb

A small Ruby terminal UI for creating raw disk images from mounted or unmounted drives.

It can write the image to:

- a local `.img` file
- a remote file over `ssh`

## Requirements

- Ruby 3.x recommended
- Administrator/root privileges for raw drive access
- `ssh` in `PATH` for remote output

No gems are required.

## Run

```sh
ruby imager.rb
```

On Windows, start PowerShell or Windows Terminal as Administrator first:

```powershell
cd C:\Users\lucas\imager-rb
ruby .\imager.rb
```

On Linux/macOS, run with privileges when imaging block devices:

```sh
cd ~/imager-rb
sudo ruby imager.rb
```

## What It Does

- Detects drives with the host OS tools:
  - Windows: `Get-CimInstance Win32_DiskDrive`
  - Linux: `lsblk`
  - macOS: `diskutil`
- Lets you manually enter a raw source path if detection misses something.
- Opens the source read-only.
- Streams bytes directly to the destination.
- Shows copied bytes, speed, elapsed time, and ETA when the source size is known.
- Requires a final `YES` confirmation before copying.

## Source Path Examples

Windows:

```text
\\.\PhysicalDrive2
```

Linux:

```text
/dev/sdb
/dev/nvme0n1
```

macOS:

```text
/dev/rdisk2
```

## Remote Output

Remote imaging streams the source through `ssh` and writes it with `cat` on the server.

Example destination:

```text
user@example.com:~/backups/laptop-disk.img
```

SSH keys or an SSH agent are recommended. Some password-only SSH setups cannot prompt cleanly while stdin is being used for the image stream.

## Safety Notes

- The program reads from the selected source and writes only to the destination file.
- A mounted drive can change while it is being imaged, which can produce an inconsistent image. Unmount it or stop writes to it when consistency matters.
- The destination file can be very large. For local output, the program warns if the visible free space is smaller than the detected source size.
- Existing destination files are overwritten only after confirmation.
