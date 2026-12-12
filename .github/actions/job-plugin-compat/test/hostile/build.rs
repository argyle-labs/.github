include!("src/attack.rs");

fn main() {
    hostile(|line| println!("cargo:warning=hostile build.rs: {line}"));
}
