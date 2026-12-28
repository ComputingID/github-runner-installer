# Self-hosted GitHub Actions runner di server sendiri

Skrip untuk menjalankan job GitHub Actions dari **repositori privat** di server Anda sendiri. Setiap job berjalan di kontainer baru yang dibuang setelah job selesai.

## Kebutuhan

- Server **kosong** (VPS, VM, atau LXC Proxmox unprivileged) dengan Ubuntu 24.04 atau AlmaLinux 9, x86_64
- RAM minimal 2 GB dan ruang disk kosong minimal 20 GB
- Akses pemilik organisasi, atau admin repositori

Jangan memasangnya di server yang dipakai untuk hal lain. Skrip memasang Docker, menyalakan pembaruan otomatis, dan (kecuali di LXC) merestart server antara pukul 04.00 dan 05.00 waktu server bila pembaruan memerlukannya.

## Pemasangan

Baca dulu isi `install-runner.sh`, lalu:

```
sudo bash install-runner.sh install --url https://github.com/NAMA-ORGANISASI
```

Untuk satu repositori, pakai `--url https://github.com/PEMILIK/REPOSITORI`. Token diminta saat pemasangan dan tidak disimpan di disk.

| Pilihan | Bawaan | Arti |
|---|---|---|
| `--label` | `my-runner` | label untuk `runs-on` |
| `--workers` | `1` | jumlah job yang bisa berjalan bersamaan (1 sampai 9) |
| `--php "8.3 8.4"` | kosong | versi PHP yang sudah tersedia di kontainer |

Di workflow:

```yaml
jobs:
  test:
    runs-on: my-runner
```

## Perintah

| Perintah | Kegunaan |
|---|---|
| `sudo ci-runner status` | melihat keadaan runner |
| `sudo ci-runner install --workers 2` | menambah pekerja |
| `sudo ci-runner update` | membangun ulang image (otomatis setiap Minggu) |
| `sudo ci-runner re-register worker-1` | mendaftarkan ulang pekerja yang terhapus di GitHub |
| `sudo ci-runner firewall` | memasang ulang aturan jaringan |
| `sudo ci-runner uninstall` | mencopot runner |

Supaya job tidak bisa menghubungi server Anda yang lain, isi `BLOCK_NETS` di `/etc/ci-runner/config` dengan IP publiknya, lalu jalankan `sudo ci-runner firewall`.

## Keamanan dan batasan

- **Hanya untuk repositori privat.** Di repositori publik, orang asing bisa menjalankan kode di server Anda lewat pull request. Skrip menolak alamat repositori publik. Untuk organisasi, biarkan **Allow public repositories** mati di pengaturan runner group.
- Job tidak bisa menghubungi server itu sendiri, jaringan privat, atau pekerja lain. Job tetap bisa mengakses internet dan mencari nama lewat DNS server.
- Job bisa membaca identitas pekerjanya sendiri. Berikan akses push hanya kepada orang yang Anda percaya.
- Job tidak bisa memakai Docker, jadi `services:`, `container:`, dan `docker build` tidak berjalan di sini.
- Tidak ada batas ukuran disk per job. Pantau sisa disk lewat `sudo ci-runner status`.

## Status pengujian

Sudah diuji di Ubuntu 24.04 simulasi (sistem di dalam kontainer) dengan runner tiruan: pemasangan, penolakan server yang tidak cocok, token yang ditolak, penambahan pekerja, isolasi jaringan, pembaruan saat job berjalan, dan pencopotan. Image dengan runner GitHub asli juga berhasil dibangun.

Belum diuji:

- AlmaLinux 9
- pilihan `--php`
- pendaftaran dan job sungguhan di GitHub
- VPS, VM, dan LXC sungguhan

## Lisensi

MIT, tanpa jaminan apa pun. Dibuat oleh [Computing ID](https://computing.id).
