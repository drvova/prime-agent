# Native coding agent: Odin + Janet

This repository holds one native coding agent, `omp`. It is one executable: an Odin host
that owns memory, processes, network, files, terminal, storage, credentials and
isolation, with the agent itself written in embedded Janet. No Bun, Node, TypeScript,
Python or Rust runs at run time.

| | Directory | What it is |
| --- | --- | --- |
| `omp` | [`omp/`](omp/README.md) | A port of OMP ([oh-my-pi](https://github.com/can1357/oh-my-pi)) that runs on OMP's own `~/.omp` data, next to an OMP install. Progress and known gaps: [`omp/LEDGER.md`](omp/LEDGER.md). |

It is Linux-only for now. Its README covers building (Odin, a static Janet library,
libcurl and SQLite development packages), running and testing.

## Prime Agent

The Rust Prime Agent and its Odin + Janet port (`prime-odin`, in `odin-port/`) that this
repository used to hold were removed from the tree. Their source is in the git history up
to those changes. Copies of the Rust agent already installed keep updating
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

`omp`'s Odin + Janet foundation comes from Prime Agent; if you use it in research, cite the
original:

```bibtex
@article{karten2026prime,
  title={Prime Agent: A Self-Improving RLM Harness},
  author={Karten, Seth and Zhang, Alex L. and Thomas, Kevin and Müller, Sebastian and Bakouch, Elie and Auras, Daniel and Senghaas, Mika and Obeid, Fares and Dunas, Konstantin and Hagemann, Johannes and Jaghouar, Sami},
  journal={arXiv preprint arXiv:2608.23552},
  year={2026}
}
```
