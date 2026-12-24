package expo.modules.send

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NamesTest {
  @Test fun acceptsNamesAndFolders() {
    for (path in listOf("photo.jpg", "trip/day 1/it's 📷.txt", ".hidden", "a..b", "...")) assertTrue(path, Receiver.isSafe(path))
  }

  @Test fun refusesPathsThatLeaveTheFolder() {
    for (path in listOf("", ".", "..", "/etc/hosts", "../a", "a/../../b", "a//b", "a/", "a\u0000b", "x".repeat(256)))
      assertFalse(path, Receiver.isSafe(path))
  }

  @Test fun numbersNames() {
    assertEquals("photo.jpg", Selection.numbered("photo.jpg", 1))
    assertEquals("photo 2.jpg", Selection.numbered("photo.jpg", 2))
    assertEquals("notes 3", Selection.numbered("notes", 3))
    assertEquals(".env 2", Selection.numbered(".env", 2))
  }
}
