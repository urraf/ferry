package app.ferry.android

import org.junit.Assert.assertEquals
import org.junit.Test

class ProtoTest {
    @Test fun chunkMath() {
        val cs = 4L shl 20
        assertEquals(0, Proto.chunkCount(0, cs))
        assertEquals(1, Proto.chunkCount(1, cs))
        assertEquals(1, Proto.chunkCount(cs, cs))
        assertEquals(2, Proto.chunkCount(cs + 1, cs))
        assertEquals(1L, Proto.chunkLen(cs + 1, cs, 1))
        // largest allowed size: no overflow in counts or offsets
        val max = Proto.MAX_SIZE
        val n = Proto.chunkCount(max, cs)
        assertEquals(max / cs, n)
        assertEquals(cs, Proto.chunkLen(max, cs, n - 1))
    }

    @Test fun sanitize() {
        assertEquals(listOf("a", "b.txt"), Proto.sanitize("../a/./b.txt"))
        assertEquals(listOf("file"), Proto.sanitize("/../.."))
        assertEquals(listOf("a_b"), Proto.sanitize("a\\b"))
        assertEquals(listOf("x_y_z"), Proto.sanitize("x:y\u0000z"))
        assertEquals(listOf("dir", "name"), Proto.sanitize("dir//name. "))
        assertEquals(200, Proto.sanitize("é".repeat(150))[0].toByteArray().size)
    }

    @Test fun transferIdVector() {
        // sha256("S\na\t1\t0\n")[0:32]
        val files = listOf(FileEntry("a", 1, null, 0))
        val id = Proto.transferId("S", files)
        val expect = java.security.MessageDigest.getInstance("SHA-256").digest("S\na\t1\t0\n".toByteArray())
            .joinToString("") { "%02x".format(it) }.substring(0, 32)
        assertEquals(expect, id)
    }
}
