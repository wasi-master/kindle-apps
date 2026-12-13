# Kindle apps

Apps for jailbroken Kindles. Those with their own repository are linked here as submodules.

| Folder | What it is |
|---|---|
| [sleeve](https://github.com/wasi-master/sleeve) | A music player with podcasts, audiobooks and radio. [Try it in a browser](https://wasi-master.github.io/sleeve/) |
| [inkling](https://github.com/wasi-master/inkling) | An AI chat app that runs on the Kindle itself |
| [kpm-repo](https://github.com/wasi-master/kpm-repo) | A KPM repository, for installing the apps with the Kindle's package manager |
| [kindlebangla.koplugin](kindlebangla.koplugin) | A KOReader plugin for finding and downloading books from kindlebangla.com |

Get everything at once:

```sh
git clone --recurse-submodules https://github.com/wasi-master/kindle-apps
```

Move the submodules to their newest commits:

```sh
git submodule update --remote --merge
```

Sleeve and Inkling build against libraries copied from a Kindle into `sleeve/sysroot`, which Inkling reaches through a link: `ln -s ../sleeve/sysroot inkling/sysroot`. [Sleeve's notes](https://github.com/wasi-master/sleeve/blob/main/NOTES.md) list the files.
