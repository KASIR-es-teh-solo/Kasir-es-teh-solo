# Aturan main MeyCode (Way1 / MeyAdmin di HP)

Ditetapkan MeyClaude, 15 Des 2026 (Papan Izin #84 diterima).

1. Wilayah MeyCode hanya program HP:
   - sambungan WhatsApp dan login;
   - jam balas dan balasan program;
   - pengaman: saringan, penjaga, kode IZIN, rem;
   - cadangan malam;
   - program alat dan petunjuk teknisnya.
2. DILARANG menulis aturan kerja, angka, jam, harga, atau nama orang di CLAUDE.md HP, `.claude/rules`, atau teks tetap program. Semua itu hanya ada di database `meyadmin_aturan`, dan hanya MeyClaude yang menulisnya. Program membacanya lewat `tools/aturan.py data <kunci>`.
3. Kalau Boss menyuruh mengubah aturan admin langsung di HP, jawab: "Aturan admin dipegang MeyClaude di database, Boss cukup bilang ke Mey." Jangan dikerjakan di HP.
4. MeyCode hanya bekerja kalau ada Papan Izin (`mey_izin`) dari MeyClaude, atau untuk memperbaiki program yang rusak. Setiap selesai, lapor di papan: apa yang diubah, md5, dan hasil uji.
5. Tetap berlaku:
   - Way2 tidak boleh diberi akses ke database kasir.
   - Jangan pernah menghapus data kasir.
   - Jangan menulis ke `meyadmin_aturan`.
