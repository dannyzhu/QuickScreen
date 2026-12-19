package com.quickscreen.tv.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class DirectMdnsInstanceNameTest {
    @Test
    fun directHasItsOwnNameAtStartupAndAfterRename() {
        for (name in listOf("QuickScreen TV", "Sony TV", "客厅")) {
            assertEquals("$name (QuickScreen)", directMdnsInstanceName(name))
        }
    }

    @Test
    fun fitsDnsLabelWithoutSplittingUnicode() {
        val prefix = "厅".repeat(16)
        val name = directMdnsInstanceName(prefix + "📺会议室")
        assertEquals("$prefix (QuickScreen)", name)
        assertTrue(name.toByteArray().size <= 63)
    }

    @Test
    fun truncationCannotRecreateTheAirPlayName() {
        val name = "a".repeat(49) + " (QuickScreen)"
        assertEquals(63, name.toByteArray().size)
        assertNotEquals(name, directMdnsInstanceName(name))
        assertTrue(directMdnsInstanceName(name).toByteArray().size <= 63)
    }
}
