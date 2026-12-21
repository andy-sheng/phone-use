package cn.andysheng.phoneuse.mobile.media

import androidx.compose.ui.unit.IntSize
import cn.andysheng.phoneuse.mobile.media.CompositeLayout.Cell
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class CompositeLayoutTest {
    private fun ids(count: Int) = (0 until count).map { "d$it" }

    private fun sized(count: Int, width: Int, height: Int) = ids(count).associateWith { IntSize(width, height) }

    @Test
    fun twoDevicesSitSideBySide() {
        val layout = CompositeLayout.of(ids(2), sized(2, 1000, 2000), 1920)
        assertEquals(1920, layout.width)
        assertEquals(1920, layout.height)
        assertEquals(Cell(0, 0, 960, 1920), layout.cells["d0"])
        assertEquals(Cell(960, 0, 960, 1920), layout.cells["d1"])
    }

    @Test
    fun threeDevicesSitInARow() {
        val layout = CompositeLayout.of(ids(3), sized(3, 1000, 2000), 1920)
        assertEquals(1920 to 1280, layout.width to layout.height)
        assertEquals(listOf(0, 640, 1280), ids(3).map { layout.cells.getValue(it).x })
        assertTrue(layout.cells.values.all { it.width == 640 && it.height == 1280 && it.y == 0 })
    }

    @Test
    fun aShortLastRowIsCenteredAndTheFirstRowIsOnTop() {
        // Five pictures twice as tall as wide: three above, two centered below.
        val layout = CompositeLayout.of(ids(5), sized(5, 1000, 2000), 1920)
        assertEquals(1440 to 1920, layout.width to layout.height)
        assertEquals(Cell(0, 960, 480, 960), layout.cells["d0"])
        assertEquals(Cell(480, 960, 480, 960), layout.cells["d1"])
        assertEquals(Cell(960, 960, 480, 960), layout.cells["d2"])
        assertEquals(Cell(240, 0, 480, 960), layout.cells["d3"])
        assertEquals(Cell(720, 0, 480, 960), layout.cells["d4"])
    }

    @Test
    fun cellsTakeTheTallestPicturesShape() {
        val sizes = mapOf("d0" to IntSize(1000, 2000), "d1" to IntSize(2000, 1000), "d2" to IntSize(0, 0))
        val layout = CompositeLayout.of(ids(3), sizes, 1920)
        // The landscape picture does not flatten the cells, and the unknown size is left out.
        assertTrue(layout.cells.values.all { it.height == it.width * 2 })
    }

    @Test
    fun withoutSizesCellsAreShapedLikeAPhone() {
        val layout = CompositeLayout.of(ids(2), emptyMap(), 1920)
        val cell = layout.cells.getValue("d0")
        assertEquals(888, cell.width)
        assertTrue(abs(cell.height - 1920) <= 2)
        assertEquals(1776, layout.width)
    }

    @Test
    fun sizesAreEvenAndWithinTheLongSide() {
        for (count in 2..9) {
            for ((width, height) in listOf(1080 to 2400, 1170 to 2532, 1640 to 2360, 2400 to 1080)) {
                val layout = CompositeLayout.of(ids(count), sized(count, width, height), 1920)
                assertTrue(layout.width % 2 == 0 && layout.height % 2 == 0)
                assertTrue(maxOf(layout.width, layout.height) in 1800..1920)
                val cells = layout.cells.values.toList()
                assertEquals(count, cells.size)
                for (cell in cells) {
                    assertTrue(cell.x >= 0 && cell.y >= 0)
                    assertTrue(cell.x + cell.width <= layout.width && cell.y + cell.height <= layout.height)
                }
                for (i in cells.indices) for (j in i + 1 until cells.size) {
                    val a = cells[i]
                    val b = cells[j]
                    val apart = a.x + a.width <= b.x || b.x + b.width <= a.x || a.y + a.height <= b.y || b.y + b.height <= a.y
                    assertTrue("cells $i and $j of $count overlap", apart)
                }
            }
        }
    }

    @Test
    fun anEncodersAlignmentPadsTheCanvasAroundTheGrid() {
        val layout = CompositeLayout.of(ids(2), sized(2, 1000, 2000), 1000, widthAlignment = 16, heightAlignment = 16)
        assertEquals(1008 to 1008, layout.width to layout.height)
        assertEquals(Cell(4, 4, 500, 1000), layout.cells["d0"])
        assertEquals(Cell(504, 4, 500, 1000), layout.cells["d1"])
    }

    @Test
    fun picturesFitTheirCellsWhole() {
        val cell = Cell(0, 0, 500, 1000)
        assertEquals(Cell(4, 8, 492, 984), CompositeLayout.fit(cell, 1000, 2000))
        // A rotated device lies across its cell, centered.
        assertEquals(Cell(4, 377, 492, 246), CompositeLayout.fit(cell, 2000, 1000))
        assertEquals(Cell(104, 8, 492, 984), CompositeLayout.fit(Cell(100, 0, 500, 1000), 500, 1000))
        assertNull(CompositeLayout.fit(cell, 0, 1000))
        assertNull(CompositeLayout.fit(Cell(0, 0, 8, 8), 10, 10))
    }
}
