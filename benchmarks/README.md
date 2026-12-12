# Norsa benchmarks

This folder holds a small benchmark harness for the Norsa CLI and static site build.

## Run locally

From the project root:

```bash
bash benchmarks/run.sh
```

It prints:
- CLI build time and binary size
- Static site build time and output size
- `ns version`

## Run on Google Colab

1. Open Google Colab: https://colab.research.google.com
2. File -> Upload notebook, choose `benchmarks/norsa_colab.ipynb`.
3. Run all cells. The notebook installs Zig, clones this repo, builds Norsa, and runs the benchmark.

Or run this in a Colab cell:

```python
!apt-get -qq install xz-utils time
!wget -q https://ziglang.org/download/0.17.1/zig-linux-x86_64-0.17.1.tar.xz
!tar -xf zig-linux-x86_64-0.17.1.tar.xz
!export PATH=$PWD/zig-linux-x86_64-0.17.1:$PATH && zig version
!git clone https://codeberg.org/sadikahasan6/Norsa.git
%cd Norsa
!export PATH=/content/zig-linux-x86_64-0.17.1:$PATH && bash benchmarks/run.sh
```