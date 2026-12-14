# Provenance of the measurement rounds

Our measurement rounds ran from a private repository of this harness. Its commit SHAs are listed below so
that every round's `provenance.json` (written by each cell, see [infra/gcp](../infra/gcp/README.md)) can be matched to
the code it ran; those commits do not exist in this public repository.

## What this repository contains

The public tree is one snapshot of the harness:

- the tree of private commit `c174e1391272426889ab12b67a9228fc91879e89` (`c174e13`), the harness of the
  reviewer-feedback rounds below. It contains every change of the earlier round harnesses (`25ea715`, `c2d9809` and
  `b15ef58` are its ancestors);
- plus the change of private commit `a11f9d3` over `25ea715`: `FFMPEG_READRATE_CATCHUP`, passed by `docker-compose.yml`
  to every FFmpeg publisher, whose `entrypoint.sh` turns it into FFmpeg's `-readrate_catchup` (unset keeps FFmpeg's
  default). The read-rate catch-up rounds below ran it;
- plus `infra/gcp/` as of private commit `92cb937`;
- plus documentation, identifier sanitization, base images pinned by digest, and the receiver's default libmoq pinned to
  the commit of the rounds' media builds (`LIBMOQ_COMMIT`, see below). The base image digests are those current on
  2026-12-11, not necessarily the ones the rounds pulled; each round's `provenance.json` records the image IDs it built.

Functionally, a round's harness is the public tree with the features it predates left unused: the suites it did not
run, and `FFMPEG_READRATE_CATCHUP` unset for every round except the catch-up rounds.

## Rounds

Each round ran its suites (`benchmark/tests/<NN>_*.yaml`) on every lane, once per replica, on its own GCE cells. The
kernel congestion control is the cells' `net.ipv4.tcp_congestion_control`, which only the RTMP lanes use (TCP); the
QUIC congestion control of the MoQ lanes is fixed by the media build.

| Round | Harness (private SHA) | Media build | Kernel CC | Suites | Replicas |
|---|---|---|---|---|---|
| `r2-final-cubic` | `25ea7159f3b33e28fbbc117b2809434f12a3448d` (tag `mhv27-r2-final`) | `20261030-194143-cubic` | cubic | 1, 2, 3, 5, 6, 8 | 10 |
| `r2-final-bbr` | `25ea7159f3b33e28fbbc117b2809434f12a3448d` (tag `mhv27-r2-final`) | `20261030-194143-bbr` | bbr | 1, 2, 3, 5, 6, 8 | 10 |
| `r2-s8b-cubic` | `c2d980977cc0e9ad77352d3d37cd0a711588907a` | `20261030-194143-cubic` | cubic | 8 | 10 |
| `r2-s8b-bbr` | `c2d980977cc0e9ad77352d3d37cd0a711588907a` | `20261030-194143-bbr` | bbr | 8 | 10 |
| `r2-g1-srt` | `b15ef587deaec05beaf057703298c606102b4263` | `20261030-194143-cubic` | cubic | 2, 3, 8 | 10 |
| `r2-g2-delay` | `b15ef587deaec05beaf057703298c606102b4263` | `20261030-194143-cubic` | cubic | 9, 10, 11 | 10 |
| `r2-g3-qlog` | `b15ef587deaec05beaf057703298c606102b4263` | `20261030-194143-cubic` | cubic | 6 | 2 |
| Reviewer feedback: BBR control | `c174e1391272426889ab12b67a9228fc91879e89` | B3 (bbr) | cubic | 2, 8 | 10 |
| Reviewer feedback: BBRv1 | `c174e1391272426889ab12b67a9228fc91879e89` | B4 (bbr1) | cubic | 2, 8 | 10 |
| Reviewer feedback: BBRv1, kernel BBR | `c174e1391272426889ab12b67a9228fc91879e89` | B4 (bbr1) | bbr | 2, 8 | 10 |
| Reviewer feedback: BBR, OBS lanes | `c174e1391272426889ab12b67a9228fc91879e89` | `20261030-194143-bbr` | bbr | 2, 8 | 10 |
| Reviewer feedback: BBRv1, QUIC traces | `c174e1391272426889ab12b67a9228fc91879e89` | B4 (bbr1) | cubic | 8 | 2 |
| Reviewer feedback: RTMP with TCP_NODELAY | `c174e1391272426889ab12b67a9228fc91879e89` | `20261030-194143-cubic` | cubic | 1 | 10 |
| Reviewer feedback: jitter in order, CUBIC | `c174e1391272426889ab12b67a9228fc91879e89` | `20261030-194143-cubic` | cubic | 12 | 10 |
| Reviewer feedback: jitter in order, BBR | `c174e1391272426889ab12b67a9228fc91879e89` | `20261030-194143-bbr` | bbr | 12 | 10 |
| `rr-catchup-cubic` | `a11f9d3bb12b64a486fb27d98cf70d0ad37668b1` (`25ea715` + read-rate catch-up) | `20261030-194143-cubic` | cubic | 2, 5 | 10 |
| `rr-catchup-bbr` | `a11f9d3bb12b64a486fb27d98cf70d0ad37668b1` (`25ea715` + read-rate catch-up) | `20261030-194143-bbr` | bbr | 2, 5 | 10 |
| `rr-catchup-cubic-s8` | `0c09fea303fafc3b4a4cd85c5656b7ebfb5a7638` (`c2d9809` + read-rate catch-up) | `20261030-194143-cubic` | cubic | 8 | 10 |
| `rr-catchup-bbr-s8` | `0c09fea303fafc3b4a4cd85c5656b7ebfb5a7638` (`c2d9809` + read-rate catch-up) | `20261030-194143-bbr` | bbr | 8 | 10 |

The four `rr-catchup-*` rounds set `ffmpeg_readrate_catchup = 10` (FFmpeg's `-readrate_catchup 10`); no other round
sets it. Suite 12 (jitter without reordering) and the RTMP FFmpeg lane with `TCP_NODELAY` exist from `c174e13` on.
The reviewer-feedback rounds also include a one-replica verification of suite 12 and the two media-build runs that
produced builds B3 and B4.

## Media builds

The publishers and libmoq come from media builds that compile every component from source on Ubuntu 26.04.1 LTS x86_64.
Each is published, byte-identical, as a pre-release of [qualabs/moq-media-builds](https://github.com/qualabs/moq-media-builds):
[`mhv27-paper-20261030-194143-cubic`](https://github.com/qualabs/moq-media-builds/releases/tag/mhv27-paper-20261030-194143-cubic),
[`mhv27-paper-20261030-194143-bbr`](https://github.com/qualabs/moq-media-builds/releases/tag/mhv27-paper-20261030-194143-bbr),
[`mhv27-paper-20261117-bbr`](https://github.com/qualabs/moq-media-builds/releases/tag/mhv27-paper-20261117-bbr) (B3) and
[`mhv27-paper-20261117-bbr1`](https://github.com/qualabs/moq-media-builds/releases/tag/mhv27-paper-20261117-bbr1) (B4).
The sha256 below identify the exact artifacts each round used and match each release's `SHA256SUMS`. Each build also
ships a `BUILDINFO.md` listing its component commits.

| Build | Built (UTC) | QUIC CC (libmoq) | Artifact | sha256 |
|---|---|---|---|---|
| `20261030-194143-cubic` | 2026-10-30T19:40:58Z | cubic | `ffmpeg-3bca28af-x264-648699ee-linux-x86_64.tar.gz` | `f60914ba193735c84b415b3367a588975a231b6f358cd629fec3a248fddf4dd4` |
| | | | `x264-648699ee-linux-x86_64.tar.gz` | `9a2b6319e7aea7b9627ce28eaca7df8debb7ae706053576bc328a2fe7e82aef6` |
| | | | `obs-studio-32.2.1-d07a5781a-x86_64-ubuntu-gnu.deb` | `edaee662684c3f7e999aada2837d015b002dcc34bbfdc5f433a873580cb84fa7` |
| | | | `obs-moq-1.0.0-x86_64-linux-gnu.deb` | `bbaa978f6716f0d1dd2c3637f57c8a5e80c02fde021f879118cca912e5b400dd` |
| | | | `BUILDINFO.md` | `067f8c92b03397e58a6790d0a410b83884aa62a6e1b54c6d7b6adfeb3f9d509d` |
| `20261030-194143-bbr` | 2026-10-30T18:51:10Z | bbr | `ffmpeg-3bca28af-x264-648699ee-linux-x86_64.tar.gz` | `acbd36b296c53acf813fa4c2be6adefcc94f6ad79f72e57dac569b95822cfa63` |
| | | | `x264-648699ee-linux-x86_64.tar.gz` | `78243a56ac278c7f498080bf35da5257433741259023f48c240232bfaf8b1c69` |
| | | | `obs-studio-32.2.1-d07a5781a-x86_64-ubuntu-gnu.deb` | `6b7a9fe93a8aec3961ed9cef4c47c83034ea62a879730b4b24cacfe505d32c54` |
| | | | `obs-moq-1.0.0-x86_64-linux-gnu.deb` | `fc9e5c7795adbc023528711c3f99d8341c63fe136b6e487070880caac9809bf7` |
| | | | `BUILDINFO.md` | `c96fe5a9081d76373e6b9f2670983fe433a6db90ea14ca447394f31724589b60` |
| B3 (reviewer feedback, bbr) | 2026-11-17T11:41:23Z | bbr | `ffmpeg-3bca28af-x264-648699ee-linux-x86_64.tar.gz` | `9ba59491c70c5cd444dd746cbd541bf99b24a4884f0b6ddce97780d6a3f51469` |
| | | | `x264-648699ee-linux-x86_64.tar.gz` | `05030d1508a60e3c406aceb3f365f6cdbcb3de0305feee8e6a8a0c0bb59aa4d7` |
| | | | `BUILDINFO.md` | `a3772b0ce3d5edb869845090053e3eb17c3b277c979df2226e0614a26426c7cc` |
| B4 (reviewer feedback, bbr1) | 2026-11-17T11:41:26Z | bbr1 | `ffmpeg-3bca28af-x264-648699ee-linux-x86_64.tar.gz` | `34e7b52d807bcc68c43362ebda1bebab9b13d10b48e28ae052d66b1348d3e929` |
| | | | `x264-648699ee-linux-x86_64.tar.gz` | `9ab972a67d5ee2c9ba5a175b57522356ec918fb0a9b897f9bc714bfd79fcb7d6` |
| | | | `BUILDINFO.md` | `a7f32d6c67efd1418be79423ede291f4b182166e1ba187cb58e463de7934f11d` |

B3 and B4 build FFmpeg only (no OBS packages); they differ from `20261030-194143-bbr` in the QUIC congestion control
compiled into libmoq (`bbr` and `bbr1`, as their `BUILDINFO.md` declare), not in any component commit.

## Components

Every media build above was built from the same component commits:

| Component | Repository | Commit |
|---|---|---|
| FFmpeg (with the MoQ muxer) | [openmoq/FFmpeg](https://github.com/openmoq/FFmpeg/commit/b30809d120253c004eda83ed4a6df18bfa34394d) | `b30809d120253c004eda83ed4a6df18bfa34394d` (tree `c6597bc04220b1db3ee2bfcc91f34fa294442fd0`); built as qualabs/moq-mpeg `3bca28aff75a5cc689802612af0726f6017bbf1d`, see below |
| x264 (with the latency SEI) | [qualabs/moq-x264](https://github.com/qualabs/moq-x264/commit/648699ee2cd3fa57b4387aee9adaf6660cbc7fa1) | `648699ee2cd3fa57b4387aee9adaf6660cbc7fa1` |
| libmoq | [qualabs/moq5](https://github.com/qualabs/moq5) | `c55be9bc681cc356c748d9b95884e56beca82d98` (tag `mhv27-paper-libmoq`) |
| OBS Studio | [openmoq/obs-studio](https://github.com/openmoq/obs-studio) | `d07a5781a7b9fbf5e3b08cfbdc31ff3344db6fc6` |
| obs-moq | [openmoq/openmoq-plugin](https://github.com/openmoq/openmoq-plugin) | `f9f42fc19faff1389dc67e4de52df3bfe748d8b4` |
| libdatachannel | [paullouisageneau/libdatachannel](https://github.com/paullouisageneau/libdatachannel) | `v0.24.6` (`6b1e2e620f1e37f0eafeee702eaea0043cb305fd`) |

The builds compiled FFmpeg from `3bca28aff75a5cc689802612af0726f6017bbf1d` of a private fork, qualabs/moq-mpeg. That
commit has the same tree (`c6597bc04220b1db3ee2bfcc91f34fa294442fd0`) as the public
[openmoq/FFmpeg `b30809d1`](https://github.com/openmoq/FFmpeg/commit/b30809d120253c004eda83ed4a6df18bfa34394d)
("Feat: multitrack", 2026-10-19), so the source is identical and only the history differs; `b30809d1` is on
openmoq/FFmpeg's `master` and is contained in its tags `moq-0.1.0` and `moq-0.2.0`. Against upstream FFmpeg the MoQ
support is `libavformat/moqenc.c` plus one line each in `configure`, `libavformat/Makefile` and
`libavformat/allformats.c`. Its `configure` only requires `libmoq-service >= 0.1.0`, so the libmoq the binaries link is
the one in the table: qualabs/moq5 `c55be9bc681cc356c748d9b95884e56beca82d98` (tag `mhv27-paper-libmoq`).

Later openmoq/FFmpeg commits change the muxer's behaviour and are not in the measured build: explicit publisher
priorities (audio 64, video 128, where the measured build used libmoq's default), a different version offer under
`moq_draft=auto`, stricter parsing of `moq_namespace`, the LOC capture time taken as a shared offset plus the packet's
pts instead of the wall clock per packet, and no interleaving wait after the first packet. The last two change what
latency measurements mean, so results from a build that includes them are not comparable with these rounds.

OBS Studio, obs-moq and libdatachannel are only in the `20261030-194143-*` builds. The MoQ receiver
(`subscribers/moq/Dockerfile`) builds libmoq at the same commit: its `LIBMOQ_COMMIT` defaults to
`c55be9bc681cc356c748d9b95884e56beca82d98`, and the GCP cells pass the `libmoq` commit of each build's `BUILDINFO.md`.
