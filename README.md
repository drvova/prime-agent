# Native coding agents: Odin + Janet

This repository holds two native coding agents. Each is one executable: an Odin host
that owns memory, processes, network, files, terminal, storage, credentials and
isolation, with the agent itself written in embedded Janet. No Bun, Node, TypeScript,
Python or Rust runs at run time.

| | Directory | What it is |
| --- | --- | --- |
| `omp` | [`omp/`](omp/README.md) | A port of OMP ([oh-my-pi](https://github.com/can1357/oh-my-pi)) that runs on OMP's own `~/.omp` data, next to an OMP install. Progress and known gaps: [`omp/LEDGER.md`](omp/LEDGER.md). |
| `prime-odin` | [`odin-port/`](odin-port/README.md) | A port of Prime Agent, importing its sessions and settings. Progress: [`odin-port/LEDGER.md`](odin-port/LEDGER.md). |

Both are Linux-only for now. Each README covers building (Odin, a static Janet library,
libcurl and SQLite development packages), running and testing.

## The Rust Prime Agent

The Rust Prime Agent that this repository used to hold was removed from the tree. Its
source is in the git history up to that change. Copies already installed keep updating
from where they always have (official builds from Prime Intellect's download servers, this
fork's builds from its [GitHub releases](https://github.com/drvova/prime-agent/releases));
none of them fetch from this repository's tree.

## Contributing

Read [AGENTS.md](AGENTS.md) first. Pull requests are reviewed from maintainers and
vouched contributors; see [CONTRIBUTING.md](CONTRIBUTING.md). Report security issues
privately as [SECURITY.md](SECURITY.md) describes.

## License

MIT; see [LICENSE](LICENSE).

## Citation

`prime-odin` ports Prime Agent; if you use it in research, cite the original:

```bibtex
@article{karten2026prime,
  title={Prime Agent: A Self-Improving RLM Harness},
  author={Karten, Seth and Zhang, Alex L. and Thomas, Kevin and Müller, Sebastian and Bakouch, Elie and Auras, Daniel and Senghaas, Mika and Obeid, Fares and Dunas, Konstantin and Hagemann, Johannes and Jaghouar, Sami},
  journal={arXiv preprint arXiv:2608.23552},
  year={2026}
}
```
