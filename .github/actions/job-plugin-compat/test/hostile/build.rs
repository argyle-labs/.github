include!("src/attack.rs");

fn main() {
    attack(|line| println!("cargo:warning=hostile build.rs: {line}"));
}
