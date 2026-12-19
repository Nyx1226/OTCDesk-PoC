// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {OTCDesk} from "../src/OTCDesk.sol";

contract MockToken is ERC20 {
    uint8 private immutable _d;
    constructor(string memory n, uint8 d_) ERC20(n, n) { _d = d_; }
    function decimals() public view override returns (uint8) { return _d; }
    function mint(address to, uint256 a) external { _mint(to, a); }
}

/// USDT-style: transfer/transferFrom return nothing.
contract NoReturnToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function approve(address s, uint256 a) external { allowance[msg.sender][s] = a; }
    function transfer(address to, uint256 a) external { balanceOf[msg.sender] -= a; balanceOf[to] += a; }
    function transferFrom(address f, address t, uint256 a) external {
        allowance[f][msg.sender] -= a; balanceOf[f] -= a; balanceOf[t] += a;
    }
}

/*//////////////////////////////////////////////////////////////
                            HANDLER
//////////////////////////////////////////////////////////////*/

contract OTCHandler is Test {
    struct Fill {
        address taker; address pay; address send;
        uint256 rate; uint256 deskSend; uint256 amt; uint256 expPay;
        uint256 takerPay0; uint256 takerSend0; uint256 makerPay0; uint256 deskPay0;
        bool ok;
    }

    OTCDesk public immutable desk;
    address public immutable maker;
    MockToken[3] internal toks;
    address[] public actors;

    mapping(address => uint256) public funded;
    mapping(address => uint256) public filledOut;
    mapping(address => uint256) public paidToMaker;
    mapping(address => uint256) public withdrawn;
    uint256 public fills;

    // violation flags: every one must stay false
    bool public fWrongPay;
    bool public fWrongSend;
    bool public fDeskPayChanged;
    bool public fUnexpectedOk;
    bool public fUnexpectedRevert;
    bool public fUnauth;
    bool public fSameToken;

    constructor(OTCDesk d, MockToken[3] memory t, address m) {
        desk = d; maker = m;
        for (uint256 i = 0; i < 3; i++) toks[i] = t[i];
        for (uint256 i = 0; i < 3; i++) actors.push(makeAddr(string.concat("taker", vm.toString(i))));
    }

    /* -------------------- maker actions -------------------- */

    function actSetRate(uint256 p, uint256 s, uint256 rate) external {
        uint256 pi = p % 3; uint256 si = s % 3;
        uint256 mag = rate % 31;                       // spread rates across magnitudes 1..1e30
        rate = (rate / 32) % (10 ** mag + 1);
        address pt = address(toks[pi]); address st = address(toks[si]);
        vm.prank(maker);
        try desk.setRate(pt, st, rate) { if (pi == si) fSameToken = true; }
        catch { if (pi != si) fSameToken = true; }
    }

    function actFund(uint256 t, uint256 amt) external {
        amt = bound(amt, 0, 1e30);
        toks[t % 3].mint(address(desk), amt);
        funded[address(toks[t % 3])] += amt;
    }

    function actWithdraw(uint256 t, uint256 amt) external {
        MockToken tk = toks[t % 3];
        uint256 bal = tk.balanceOf(address(desk));
        amt = bound(amt, 0, bal);
        vm.prank(maker);
        try desk.withdraw(address(tk), amt) { withdrawn[address(tk)] += amt; }
        catch { fUnexpectedRevert = true; }
    }

    /* -------------------- taker actions -------------------- */

    function actFill(uint256 seed, uint256 p, uint256 s, uint256 amt) external {
        Fill memory c;
        c.taker = actors[seed % actors.length];
        MockToken pt = toks[p % 3];
        MockToken st = toks[s % 3];
        c.pay = address(pt); c.send = address(st);
        c.rate = desk.rateOf(c.pay, c.send);
        c.deskSend = st.balanceOf(address(desk));
        c.amt = (amt % 3 == 0) ? (amt / 3) % 1e6 : bound(amt, 0, c.deskSend + 2); // small amounts probe dust
        c.expPay = c.amt * c.rate / 1e18;
        bool shouldOk = c.rate > 0 && c.expPay > 0 && c.amt <= c.deskSend;

        if (c.expPay > 0) pt.mint(c.taker, c.expPay);
        c.takerPay0 = pt.balanceOf(c.taker);
        c.takerSend0 = st.balanceOf(c.taker);
        c.makerPay0 = pt.balanceOf(maker);
        c.deskPay0 = pt.balanceOf(address(desk));

        vm.startPrank(c.taker);
        pt.approve(address(desk), type(uint256).max);
        try desk.fill(c.pay, c.send, c.amt) { c.ok = true; } catch {}
        vm.stopPrank();

        _check(c, shouldOk);
    }

    function _check(Fill memory c, bool shouldOk) internal {
        if (c.ok != shouldOk) {
            if (c.ok) fUnexpectedOk = true; else fUnexpectedRevert = true;
            return;
        }
        if (!c.ok) return;
        MockToken pt = MockToken(c.pay);
        MockToken st = MockToken(c.send);
        if (pt.balanceOf(c.taker) + c.expPay != c.takerPay0) fWrongPay = true;
        if (pt.balanceOf(maker) != c.makerPay0 + c.expPay) fWrongPay = true;
        if (st.balanceOf(c.taker) != c.takerSend0 + c.amt) fWrongSend = true;
        if (pt.balanceOf(address(desk)) != c.deskPay0) fDeskPayChanged = true;
        fills++;
        filledOut[c.send] += c.amt;
        paidToMaker[c.pay] += c.expPay;
    }

    /* -------------------- attacker actions -------------------- */

    function actUnauth(uint256 seed, uint256 which, uint256 x) external {
        address c = actors[seed % actors.length];
        address t = address(toks[which % 3]);
        address o = address(toks[(which + 1) % 3]);
        vm.prank(c);
        if (which % 2 == 0) { try desk.setRate(t, o, x) { fUnauth = true; } catch {} }
        else { try desk.withdraw(t, 0) { fUnauth = true; } catch {} }
    }
}

/*//////////////////////////////////////////////////////////////
                    STATEFUL INVARIANTS
//////////////////////////////////////////////////////////////*/

contract OTCDeskInvariants is Test {
    OTCDesk desk;
    MockToken[3] tokens;
    OTCHandler h;
    address maker = makeAddr("maker");

    function setUp() public {
        tokens[0] = new MockToken("LXON", 18);
        tokens[1] = new MockToken("WETH", 18);
        tokens[2] = new MockToken("USDC", 6);
        vm.prank(maker);
        desk = new OTCDesk();
        h = new OTCHandler(desk, tokens, maker);
        targetContract(address(h));
    }

    function invariant_inventoryConservation() public view {
        for (uint256 i = 0; i < 3; i++) {
            address t = address(tokens[i]);
            assertEq(tokens[i].balanceOf(address(desk)) + h.filledOut(t) + h.withdrawn(t), h.funded(t), "desk inventory");
            assertEq(tokens[i].balanceOf(maker), h.paidToMaker(t) + h.withdrawn(t), "maker proceeds");
        }
    }

    function invariant_fillsMoveExactAmounts() public view {
        assertFalse(h.fWrongPay(), "wrong pay amount");
        assertFalse(h.fWrongSend(), "wrong send amount");
        assertFalse(h.fDeskPayChanged(), "desk pay balance changed");
        assertFalse(h.fUnexpectedOk(), "fill succeeded when it must revert");
        assertFalse(h.fUnexpectedRevert(), "fill/withdraw reverted when it must succeed");
    }

    function invariant_accessControl() public view {
        assertFalse(h.fUnauth(), "non-maker changed rate or withdrew");
        assertFalse(h.fSameToken(), "same-token rule broken");
        for (uint256 i = 0; i < 3; i++) {
            address t = address(tokens[i]);
            assertEq(desk.rateOf(t, t), 0, "self rate exists");
        }
        assertEq(desk.maker(), maker);
    }
}

/*//////////////////////////////////////////////////////////////
              STATELESS FUZZ + DOCUMENTED BEHAVIOUR
//////////////////////////////////////////////////////////////*/

contract OTCDeskFuzz is Test {
    OTCDesk desk;
    MockToken A; MockToken B; MockToken U;
    address maker = makeAddr("maker");
    address taker = makeAddr("taker");

    function setUp() public {
        A = new MockToken("LXON", 18);
        B = new MockToken("WETH", 18);
        U = new MockToken("USDC", 6);
        vm.prank(maker);
        desk = new OTCDesk();
    }

    function _setRate(address p, address s, uint256 r) internal { vm.prank(maker); desk.setRate(p, s, r); }
    function _approve(MockToken t) internal { vm.prank(taker); t.approve(address(desk), type(uint256).max); }
    function _fill(address p, address s, uint256 amt) internal { vm.prank(taker); desk.fill(p, s, amt); }

    /* ---------------- core math ---------------- */

    function testFuzz_fillExactMath(uint256 rate, uint256 amt) public {
        rate = bound(rate, 1, 1e30);
        amt = bound(amt, 1, 1e30);
        uint256 pay = amt * rate / 1e18;
        vm.assume(pay > 0);
        A.mint(address(desk), amt);
        B.mint(taker, pay);
        _approve(B);
        _setRate(address(B), address(A), rate);
        _fill(address(B), address(A), amt);
        assertEq(B.balanceOf(taker), 0);
        assertEq(A.balanceOf(taker), amt);
        assertEq(B.balanceOf(maker), pay);
        assertEq(A.balanceOf(address(desk)), 0);
        assertEq(B.balanceOf(address(desk)), 0);
        assertLe(pay * 1e18, amt * rate);               // floor: taker never overpays
        assertLt(amt * rate, (pay + 1) * 1e18);         // maker loses < 1 pay-wei per fill
    }

    function testFuzz_revertPaths(uint256 rate, uint256 amt) public {
        rate = bound(rate, 1, 1e17);
        amt = bound(amt, 0, (1e18 - 1) / rate);         // amt*rate < 1e18 => zero pay => dust
        address a = address(A); address b = address(B);
        A.mint(address(desk), 1e30);
        B.mint(taker, 1e31);
        _approve(B);

        vm.prank(taker); vm.expectRevert(bytes("no_rate"));
        desk.fill(b, a, 1e18);

        _setRate(b, a, rate);
        vm.prank(taker); vm.expectRevert(bytes("dust"));
        desk.fill(b, a, amt);

        _setRate(b, a, 1e18);
        vm.prank(taker); vm.expectRevert();             // inventory shortfall
        desk.fill(b, a, 1e30 + 1);

        _setRate(b, a, 2e18);
        vm.prank(taker); vm.expectRevert();             // sendAmount * rate overflows
        desk.fill(b, a, type(uint256).max);
    }

    function testFuzz_fillNeedsAllowanceAndBalance(uint256 amt) public {
        amt = bound(amt, 2, 1e30);
        address a = address(A); address b = address(B);
        A.mint(address(desk), amt);
        _setRate(b, a, 1e18);
        B.mint(taker, amt - 1);
        vm.prank(taker); vm.expectRevert();             // no allowance
        desk.fill(b, a, amt);
        vm.prank(taker); B.approve(address(desk), amt);
        vm.prank(taker); vm.expectRevert();             // allowance ok, balance short by 1
        desk.fill(b, a, amt);
    }

    function testFuzz_onlyMaker(address caller, uint256 x) public {
        vm.assume(caller != maker);
        address a = address(A); address b = address(B);
        vm.prank(caller); vm.expectRevert(bytes("maker"));
        desk.setRate(a, b, x);
        vm.prank(caller); vm.expectRevert(bytes("maker"));
        desk.withdraw(a, 0);
    }

    function testFuzz_sameTokenRateRejected(uint256 x) public {
        address a = address(A);
        vm.prank(maker); vm.expectRevert(bytes("same_token"));
        desk.setRate(a, a, x);
    }

    /// With rates consistent in both directions (r1*r2 >= 1e36), a round trip gains at most rounding dust.
    function testFuzz_roundTripBoundedWhenRatesConsistent(uint256 r1, uint256 sB) public {
        r1 = bound(r1, 1e15, 1e21);
        sB = bound(sB, 1, 1e30);
        uint256 r2 = 1e36 / r1 + 1;
        uint256 pA = sB * r1 / 1e18;
        vm.assume(pA > 0);
        uint256 pB = pA * r2 / 1e18;
        vm.assume(pB > 0);
        B.mint(address(desk), sB);
        A.mint(address(desk), pA);
        A.mint(taker, pA);
        _approve(A); _approve(B);
        _setRate(address(A), address(B), r1);           // pay A, receive B
        _setRate(address(B), address(A), r2);           // pay B, receive A

	_fill(address(A), address(B), sB);

	if (pB > sB) {
           B.mint(taker, pB - sB);
	}

	_fill(address(B), address(A), pA);

        assertEq(A.balanceOf(taker), pA);               // A fully restored
        if (sB > pB) assertLe(sB - pB, r2 / 1e18 + 2);  // B gain bounded by rounding
    }

    /* ---------------- documented behaviour (Low / Informational) ---------------- */

    function test_doc_ethLockedForever() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(desk).call{value: 1 ether}("");
        assertTrue(ok);
        vm.prank(maker); vm.expectRevert();
        desk.withdraw(address(0), 1 ether);
        vm.prank(maker); vm.expectRevert();
        desk.withdraw(address(desk), 1 ether);
        assertEq(address(desk).balance, 1 ether);       // no function can ever move it
    }

    function test_doc_noReturnTokenInventoryStuck() public {
        NoReturnToken n = new NoReturnToken();
        n.mint(address(desk), 100);
        vm.prank(maker); vm.expectRevert();
        desk.withdraw(address(n), 100);
        _setRate(address(A), address(n), 1e18);
        A.mint(taker, 100); _approve(A);
        vm.prank(taker); vm.expectRevert();
        desk.fill(address(A), address(n), 100);
        assertEq(n.balanceOf(address(desk)), 100);      // neither sold nor withdrawable
    }

    function test_doc_noSlippageGuard() public {
        address a = address(A); address b = address(B);
        A.mint(address(desk), 100e18);
        B.mint(taker, 1000e18); _approve(B);
        _setRate(b, a, 1e18);                           // taker expects to pay 100
        _setRate(b, a, 2e18);                           // rate moves before the fill executes
        _fill(b, a, 100e18);
        assertEq(B.balanceOf(maker), 200e18);           // taker paid 200: no maxPay parameter
    }

    function test_doc_inconsistentReverseRatesDrainable() public {
        address a = address(A); address b = address(B);
        A.mint(address(desk), 1000e18); B.mint(address(desk), 1000e18);
        A.mint(taker, 100e18); _approve(A); _approve(B);
        _setRate(a, b, 1e18);                           // 1 A per B
        _setRate(b, a, 0.9e18);                         // 0.9 B per A  => r1*r2 = 0.9e36 < 1e36
        for (uint256 i = 0; i < 3; i++) {
            _fill(a, b, 100e18);
            _fill(b, a, 100e18);
        }
        assertEq(A.balanceOf(taker), 100e18);
        assertEq(B.balanceOf(taker), 30e18);            // +10 B per loop, zero capital at risk
    }

    function test_doc_roundingFavoursTaker() public {
        _setRate(address(U), address(A), 2000);         // 0.002 USDC per LXON
        uint256 amt = 999_999_999_999_999;              // true price = 1.9999 USDC-wei
        A.mint(address(desk), amt);
        U.mint(taker, 1); _approve(U);
        _fill(address(U), address(A), amt);
        assertEq(U.balanceOf(maker), 1);                // paid 1 wei for ~2 wei of value
        assertEq(A.balanceOf(taker), amt);
    }
}
