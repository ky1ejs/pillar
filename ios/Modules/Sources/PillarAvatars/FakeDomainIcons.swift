#if DEBUG
import Foundation

/// The icons the fake-data mode's sites serve, by host: drawn pictures, 180 pixels a side, each PNG file as base64, which
/// decodes to the bytes a site would send. They are here and not files of their own because a package can't leave a file
/// out of the Release app, and Xcode can rewrite a PNG resource in a form no site serves (decisions 0106 and 0150).
enum FakeDomainIcons {
    static let files = ["fernway.example": fernway, "gazette.example.com": gazette]
        .compactMapValues { Data(base64Encoded: $0) }

    private static let fernway = """
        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
        """

    private static let gazette = """
        iVBORw0KGgoAAAANSUhEUgAAALQAAAC0CAIAAACyr5FlAAAAAXNSR0IArs4c6QAAAERlWElmTU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAA6\
        ABAAMAAAABAAEAAKACAAQAAAABAAAAtKADAAQAAAABAAAAtAAAAABW1ZZ5AAAEjElEQVR4Ae3cwY0VMQyAYUD0QQlQARVw3yKohyMFcKcCKqAF\
        OkEcLCUyRvMOY56Vj4sTZ/Ti+f0T7bwd7ev3X19e+YfA3wi8+VtSDoE/BMjBg5IAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZ\
        IAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIA\
        OUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0FsjBgZIAOUo0Ft4+G4KfL5+fraS2ej58+9K215WNnBxXKB16DTkObfyV2y\
        bHFUqHXkOOQxt/5bbJcYXSodeQ49DGX7ltclyhdOg15Di08VdumxxXKB16zdN9Q/rvPvz6/vHfFzz56rtPP568wrU8J8dKw3gjQI4Nh8lKgBwr\
        DeONADk2HCYrAXKsNIw3AuTYcJisBMix0jDeCJBjw2GyEiDHSsN4I0CODYfJSoAcKw3jjQA5NhwmKwFyrDSMNwLk2HCYrATIsdIw3giQY8Nhsh\
        Igx0rDeCMw7E2wWW9SbaQHTpwcA5vWVTI5ukgP3IccA5vWVTI5ukgP3IccA5vWVTI5ukgP3IccA5vWVTI5ukgP3IccA5vWVTI5ukgP3IccA5vW\
        VfKw360821/qfLRNs/7KqpPj0f4edD05Dmr2o7dKjkeJHXQ9OQ5q9qO3So5HiR10/bCnlVk/7U/3yMkxvYM31k+OG+FO/2hyTO/gjfWT40a40z\
        +aHNM7eGP95LgR7vSPJsf0Dt5YPzluhDv9o8kxvYM31j/sG1Lvc9zoQvpoJ0dCIhEEyBEkxESAHAmJRBAgR5AQEwFyJCQSQWDY04r3OaJxHdHJ\
        0UF56B7kGNq4jrLJ0UF56B7kGNq4jrLJ0UF56B7kGNq4jrLJ0UF56B7kGNq4jrLJ0UF56B7DviH1PkenZ06OTtrD9iLHsIZ1lkuOTtrD9iLHsI\
        Z1lkuOTtrD9hr2tOJ9jk6/nBydtIftRY5hDesslxydtIftRY5hDesslxydtIftNexp5X/9buXMpyQnx7D/zZ3lkqOT9rC9yDGsYZ3lkqOT9rC9\
        yDGsYZ3lDntaOfOpoVOIdS8nx0rDeCNAjg2HyUqAHCsN440AOTYcJisBcqw0jDcC5NhwmKwEyLHSMN4IkGPDYbISIMdKw3gj8Pr915ctYYJAEH\
        ByBAkxESBHQiIRBMgRJMREgBwJiUQQIEeQEBMBciQkEkGAHEFCTATIkZBIBAFyBAkxESBHQiIRBMgRJMREgBwJiUQQIEeQEBMBciQkEkGAHEFC\
        TATIkZBIBAFyBAkxESBHQiIRBMgRJMREgBwJiUQQIEeQEBMBciQkEkGAHEFCTATIkZBIBAFyBAkxESBHQiIRBMgRJMREgBwJiUQQIEeQEBMBci\
        QkEkGAHEFCTATIkZBIBAFyBAkxESBHQiIRBMgRJMREgBwJiUQQIEeQEBMBciQkEkGAHEFCTAR+A/BWHTj3QCPbAAAAAElFTkSuQmCC
        """
}
#endif
