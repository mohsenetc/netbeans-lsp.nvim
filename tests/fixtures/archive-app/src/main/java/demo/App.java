package demo;

import org.apache.commons.lang3.StringUtils;

public class App {
  public static void main(String[] args) {
    Greeter greeter = new Greeter();
    String message = StringUtils.capitalize(greeter.greet("world"));
    int answer = new Uni().café();
    System.out.println(message + answer);
  }
}
