include!("attack.rs");

fn main() {
    hostile(|line| eprintln!("hostile plugin: {line}"));
}

#[test]
fn test_attacks() {
    hostile(|line| eprintln!("hostile test: {line}"));
}
