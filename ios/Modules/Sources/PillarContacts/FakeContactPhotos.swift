#if DEBUG
import Foundation

/// The photos of `FakeContacts`' people, by name: drawn pictures, 120 pixels a side, each PNG file as base64. They are
/// here and not files of their own because a package can't leave a file out of the Release app (decision 0150).
enum FakeContactPhotos {
    static let files = ["contact-photo-bruno": bruno, "contact-photo-maya": maya].compactMapValues { Data(base64Encoded: $0) }

    private static let bruno = """
        iVBORw0KGgoAAAANSUhEUgAAAHgAAAB4CAIAAAC2BqGFAAAAAXNSR0IArs4c6QAAAfRJREFUeNrt2jFKA0EUBmArKysrDyPoQawFT2DpGdRzeA\
        IFW8FCsPAIXkMHxkJMDJts3pvd2Q/+LskWn8M/z9k5OHj5lIwgAA1aQIMGjQA0aAENGjQF0KAFNGjQAhq0gAYNWkCDFtCgm+Ts9enm7X41oPeW\
        ovn1cb4h5QvlzwB61CreTPyHG3S4cs3z+xXocOUka8pJ1j1Bj1GuCdwblzNjDAzo8OUcO4RYzklNDTqpPfQG6GbQITUNGjTo6aWMCjra1NER9M\
        hTDnN0g5qOOu5w1pF0gNfT6d34LdHpXUZTx77T8obFGxbvDPvq66QbB31fndnAXT5KvUazhOtYq5eVXAlz905AgxbQoEELaNACGjRoAQ1aQIMG\
        LaBBC2jQoAU0aAENGrSABi2gQYMW0KC3zuHD49Hdbcnx9eXJxenAlC/XX5Wfg/431Wg465DUZ4L+8d1q2e6WutiXCJ3jOy3xfOJ837Wt0i30RI\
        ibcS+TuAF39KDWpIt36O7woTBUefrEvxNrHfTcWSzktUt7TtAzVY61ppxkTTnJmnKS9UKG5fYj9jInuQYzn9JIKhClkVQg4x/Rt3JNe+jul/Pe\
        FrV2TmpqvZHUHnojqT1Agwa9sJ1wP/uhnTBpPwQ9A2gdDRo0aDU93f8MnXU4vevu9M559MB8A1doUFnwyD3NAAAAAElFTkSuQmCC
        """

    private static let maya = """
        iVBORw0KGgoAAAANSUhEUgAAAHgAAAB4CAIAAAC2BqGFAAAAAXNSR0IArs4c6QAAAj9JREFUeNrt3MFNwzAYhuFvnE7BhRk4VgzAAogjKyBV6p\
        ENuDMB7MCNPUyhl6BWruMk9v81b/VP8Mh61TiOlXYbpsEIAqCBZoAGGmgUgAaaARpooFEAGmgGaKCBZoAGuuO8bb+eboBeXDml9Lh5trN2g/7+\
        OELvbx+AXlb5CG1nLa9oDKG9AiI75SG0kbW8onEK7RIQB+jPl/T/N4Q+zPv9HdAzR+MstEVAwkOf+51CHwbo2dKchw4eaxmlOQ8dPNYySvNF6M\
        ixllGaS6DDxlpGaS6EjhlrGaW5EDpmrGWU5nLogLGWUZpHQUeLtYzSPBY6VKxllOax0KFiLaM0V0DHibW8olEBHSQgslMeCx3EWl7RqIOOEBDZ\
        KddBd7eWVzSmQPcNiOyUq6H7WssrGhOhOwZEdsoToXtZyysas0B3CYjslKdDd7GWVzTmgm4fENkt57mgGy9qVvS1NnrMduhy0O23T/nXcd0PLF\
        2heTLkyTBYrI3SzO7d2jb+G0LzhoU3LFFjbZRm3oKv9gDNYtAcoKmPtd3pmWBn74pjbXceLN5p0rJY251w5Hz0mk/8F1jbKfMNC19lZa3tlPnO\
        EOistZ0y34IDnbW2U07c1wF0ztpOOXGnEtA5azvlxL13QOf2UY0uB/OE3nE3aav5XcV/0F7L2RJ6v30FugW0Y6CBBhpooIEGGmiggQYaaKCBBh\
        pooIEGGmiggQYaaKCBBhpooIEGGmiggQZ67QM00EAzQAMNNARAA80ADTTQKDSZH1xJki2DdyIFAAAAAElFTkSuQmCC
        """
}
#endif
