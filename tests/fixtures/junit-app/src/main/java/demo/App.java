package demo;

public class App {
  public static void main(String[] args) {
    Greeter greeter = new Greeter();
    String message = greeter.greet("world");
    System.out.println(message);
  }
}
