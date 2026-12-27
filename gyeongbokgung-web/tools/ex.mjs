// Reads a job list (Oodle/Kraken compressed blocks in a .ucas file) and writes the decompressed assets.
import fs from 'fs'; import path from 'path'
const { decompress } = await import(process.env.OOZ_WASM || 'ooz-wasm')
const { ucas, jobs } = JSON.parse(fs.readFileSync(process.argv[2]))
const fd = fs.openSync(ucas, 'r')
for (const j of jobs) {
  if (j.src) {   // one Oodle stream stored inside an already extracted chunk (grouped shader code)
    const b = fs.readFileSync(j.src)
    fs.writeFileSync(j.out, b.length === j.size ? b : Buffer.from(decompress(b, j.size)))
    continue
  }
  const parts = j.blocks.map(([offset, compressed, size, method]) => {
    const b = Buffer.alloc(compressed)
    fs.readSync(fd, b, 0, compressed, offset)
    return method === 0 ? b.subarray(0, size) : Buffer.from(decompress(b, size))
  })
  fs.mkdirSync(path.dirname(j.out), { recursive: true })
  fs.writeFileSync(j.out, Buffer.concat(parts).subarray(j.skip, j.skip + j.len))
}
