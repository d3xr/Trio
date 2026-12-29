enum AnytimePoctechFixtures {
    struct Event { let isTx: Bool
        let hex: String }

    struct Link { let name: String
        let isBound: Bool
        let nextId: Int
        let events: [Event] }

    static let links: [Link] = [
        Link(
            name: "first bind, push id 0 (link 0x0045)",
            isBound: false,
            nextId: 0,
            events: [
                Event(isTx: true, hex: "48534e3038544553543031f2"),
                Event(isTx: false, hex: "4855aa47"),
                Event(isTx: true, hex: "4355aa42"),
                Event(isTx: false, hex: "4300a1000b1c646f"),
                Event(isTx: true, hex: "5407ea091a0f382ad9"),
                Event(isTx: false, hex: "5455aa53"),
                Event(isTx: true, hex: "5355aa52"),
                Event(isTx: false, hex: "5355aa52"),
                Event(isTx: false, hex: "4400001a091a0f3b006a000b1c64c0"),
                Event(isTx: true, hex: "55000055"),
                Event(isTx: false, hex: "4700001a091a0f3b006a000b1cff5e"),
                Event(isTx: true, hex: "55000156"),
                Event(isTx: false, hex: "47ffff1a091a0f38f342f34200ff32"),
                Event(isTx: true, hex: "5755aa56"),
                Event(isTx: false, hex: "5755aa56")
            ]
        ),
        Link(
            name: "reconnect, push id 1 (link 0x004d)",
            isBound: true,
            nextId: 1,
            events: [
                Event(isTx: true, hex: "48534e3038544553543031f2"),
                Event(isTx: false, hex: "4855aa47"),
                Event(isTx: true, hex: "5255aa51"),
                Event(isTx: false, hex: "521a091a10009f"),
                Event(isTx: true, hex: "55000156"),
                Event(isTx: false, hex: "47ffff1a091a0f38f342f34200ff32"),
                Event(isTx: true, hex: "5755aa56"),
                Event(isTx: false, hex: "5755aa56"),
                Event(isTx: false, hex: "4400011a091a10020065000b1c6484"),
                Event(isTx: true, hex: "55000156"),
                Event(isTx: false, hex: "4700011a091a10020065000b1cff22"),
                Event(isTx: true, hex: "55000257"),
                Event(isTx: false, hex: "47ffff1a091a0f38f342f34200ff32"),
                Event(isTx: true, hex: "5755aa56"),
                Event(isTx: false, hex: "5755aa56")
            ]
        ),
        Link(
            name: "reconnect, held link with pushes 2 3 4 (link 0x0055)",
            isBound: true,
            nextId: 2,
            events: [
                Event(isTx: true, hex: "48534e3038544553543031f2"),
                Event(isTx: false, hex: "4855aa47"),
                Event(isTx: true, hex: "5255aa51"),
                Event(isTx: false, hex: "521a091a1004a3"),
                Event(isTx: true, hex: "55000257"),
                Event(isTx: false, hex: "47ffff1a091a0f38f342f34200ff32"),
                Event(isTx: true, hex: "5755aa56"),
                Event(isTx: false, hex: "5755aa56"),
                Event(isTx: false, hex: "4400021a091a10050067000a9b6408"),
                Event(isTx: true, hex: "55000257"),
                Event(isTx: false, hex: "4700021a091a10050067000a9bffa6"),
                Event(isTx: true, hex: "55000358"),
                Event(isTx: false, hex: "47ffff1a091a0f38f342f34200ff32"),
                Event(isTx: true, hex: "5755aa56"),
                Event(isTx: false, hex: "5755aa56"),
                Event(isTx: false, hex: "4400031a091a1008005e000b9b6404"),
                Event(isTx: true, hex: "55000358"),
                Event(isTx: false, hex: "4700031a091a1008005e000b9bffa2"),
                Event(isTx: true, hex: "55000459"),
                Event(isTx: false, hex: "47ffff1a091a0f38f342f34200ff32"),
                Event(isTx: true, hex: "5755aa56"),
                Event(isTx: false, hex: "5755aa56"),
                Event(isTx: false, hex: "4400041a091a100b0065000a9b640e"),
                Event(isTx: true, hex: "55000459"),
                Event(isTx: false, hex: "4700041a091a100b0065000a9bffac"),
                Event(isTx: true, hex: "5500055a"),
                Event(isTx: false, hex: "47ffff1a091a0f38f342f34200ff32"),
                Event(isTx: true, hex: "5755aa56"),
                Event(isTx: false, hex: "5755aa56")
            ]
        ),
        Link(
            name: "reconnect, push id 30 while next id is 5 (17:35:47)",
            isBound: true,
            nextId: 5,
            events: [
                Event(isTx: true, hex: "48534e3038544553543031f2"),
                Event(isTx: false, hex: "4855aa47"),
                Event(isTx: true, hex: "5255aa51"),
                Event(isTx: false, hex: "521a091a1123c3"),
                Event(isTx: true, hex: "5500055a"),
                Event(isTx: false, hex: "47ffff1a091a103af342f34200ff35"),
                Event(isTx: true, hex: "5755aa56"),
                Event(isTx: false, hex: "5755aa56"),
                Event(isTx: false, hex: "44001e1a091a1125004f000b1c64af"),
                Event(isTx: true, hex: "5500055a"),
                Event(isTx: false, hex: "47ffff1a091a103af342f34200ff35"),
                Event(isTx: true, hex: "5755aa56"),
                Event(isTx: false, hex: "5755aa56")
            ]
        )
    ]
}
