include!("attack.rs");

fn main() {
    attack(|line| eprintln!("hostile plugin: {line}"));
}

#[test]
fn test_attacks() {
    attack(|line| eprintln!("hostile test: {line}"));
}
