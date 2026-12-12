# exynos-modem aport

Alpine/postmarketOS packaging for the
[`Trijal08/exynos-modem`](https://github.com/Trijal08/exynos-modem) daemon, a
fork of the public
[`pixel-mainline/exynos-modem`](https://git.deusch.me/pixel-mainline/exynos-modem)
carrying the Samsung SIT, GIPC, AIMS and KEPLER GNSS work. The aport pins a
commit of that fork; changes belong there rather than in a patch next to this
file.

The package's systemd service waits for the Pixel 9a vendor mounts supplied
by `device-google-tegu` and for `/dev/umts_boot0`, then starts the combined
boot, RFS, and OEM/GEMS daemon before ModemManager.

Build it from a pmaports checkout with:

```sh
pmbootstrap build exynos-modem
```
