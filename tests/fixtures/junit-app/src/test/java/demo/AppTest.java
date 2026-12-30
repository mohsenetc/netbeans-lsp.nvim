package demo;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import org.junit.jupiter.api.Test;

class AppTest {
  @Test
  void greets() {
    System.out.println("GREET_TEST_RAN");
    assertEquals("Hello, world", new Greeter().greet("world"));
  }

  @Test
  void answers() {
    System.out.println("ANSWER_TEST_RAN");
    assertTrue(true);
  }
}
