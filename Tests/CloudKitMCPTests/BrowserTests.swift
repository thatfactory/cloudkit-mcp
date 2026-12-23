import Foundation
import JavaScriptCore
import Testing

@testable import CloudKitMCP

/// Exercise the bundled browser resource in an isolated JavaScript realm without opening a browser.
struct BrowserTests {
    @Test(arguments: ["ckSession", "ckWebAuthToken", "conflict", "origin", "provider", "empty", "deadline"])
    func callback(_ scenario: String) throws {
        let realm = try #require(JSContext())
        realm.evaluateScript(
            """
            const calls = [], handlers = {}, elements = {};
            let expire;
            const popup = {closed:false,close(){this.closed=true}};
            const document = {getElementById(id){
                return elements[id] ||= {disabled:false,textContent:"",
                    addEventListener(event,handler){handlers[id]=handler},
                    click(){handlers[id]()}
                };
            }};
            const window = {location:{origin:"http://127.0.0.1:8765"},
                addEventListener(name,handler){handlers[name]=handler},
                removeEventListener(){}, open(){return popup}
            };
            const navigator = {sendBeacon(){}};
            const setInterval = () => 1, clearInterval = () => {};
            const setTimeout = handler => {expire=handler;return 1}, clearTimeout = () => {};
            const fetch = async (route,init) => {
                calls.push({route,body:init?.body});
                return {ok:true,json:async()=>({url:"https://idmsa.apple.com/synthetic",callbackOrigins:["https://cdn.apple-cloudkit.com"],expiresAt:Date.now()+600000})};
            };
            class URL {
                constructor(input) {
                    this.origin = input.replace(/:443$/, "");
                    this.hostname = this.origin.slice(8);
                    this.protocol = "https:";
                }
            }
            """)
        realm.evaluateScript(String(decoding: try Contract.bytes("recovery-page.js"), as: UTF8.self))
        try #require(realm.exception == nil)
        realm.evaluateScript(
            """
            handlers.signin();
            const origin = "https://cdn.apple-cloudkit.com:443";
            handlers.message({source:{},origin,data:{ckSession:"ignored"}});
            handlers.message({source:popup,origin:"https://wrong.example",data:{readiness:true}});
            """)
        try #require(realm.evaluateScript("calls.length")?.toInt32() == 1)
        let event: String
        switch scenario {
        case "conflict": event = "{origin,data:{ckSession:'one',ckWebAuthToken:'two'}}"
        case "origin": event = "{origin:'https://wrong.example',data:{ckSession:'hidden'}}"
        case "provider": event = "{origin,data:{errorMessage:'hidden'}}"
        case "empty": event = "{origin,data:{ckSession:''}}"
        case "deadline":
            realm.evaluateScript("expire()")
            event = "{origin,data:{ckSession:'hidden'}}"
        default: event = "{origin,data:{\(scenario):'hidden'}}"
        }
        realm.evaluateScript("const event = {source:popup,...\(event)};handlers.message(event);handlers.message(event)")
        try #require(realm.exception == nil)
        let expected = scenario == "deadline" ? "cancel" : scenario.hasPrefix("ck") ? "token" : "invalid"
        #expect(realm.evaluateScript("calls.length")?.toInt32() == 2)
        #expect(realm.evaluateScript("calls[1].route")?.toString() == expected)
        #expect(realm.evaluateScript("popup.closed")?.toBool() == true)
        #expect(realm.evaluateScript("elements.status.textContent.includes('hidden')")?.toBool() == false)
        if expected != "token" { #expect(realm.evaluateScript("calls[1].body.includes('hidden')")?.toBool() == false) }
        if expected == "invalid" {
            #expect(realm.evaluateScript("calls[1].body.includes('wrong.example')")?.toBool() == false)
        }
    }
}
