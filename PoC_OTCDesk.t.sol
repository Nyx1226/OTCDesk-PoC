
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {OTCDesk} from "../src/OTCDesk.sol";

contract PoCMockERC20 is ERC20 {
    constructor() ERC20("Mock Token", "MOCK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

// USDT-style token: transfer and transferFrom return no data.
contract PoCNoReturnToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external {
        allowance[msg.sender][spender] = amount;
    }

    function transfer(address to, uint256 amount) external {
        require(balanceOf[msg.sender] >= amount, "balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }

    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) external {
        require(allowance[from][msg.sender] >= amount, "allowance");
        require(balanceOf[from] >= amount, "balance");

        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

contract PoC_OTCDesk is Test {
    OTCDesk desk;

    address maker;
    address taker;

    function setUp() public {
        maker = address(this);
        taker = makeAddr("taker");

        desk = new OTCDesk();
    }

    // FINDING 1: ETH sent to receive() cannot be withdrawn.

    function test_PoC_ethLockedForever() public {
        vm.deal(address(this), 1 ether);

        (bool sent, ) = address(desk).call{value: 1 ether}("");
        assertTrue(sent, "ETH deposit failed");

        assertEq(address(desk).balance, 1 ether);

        vm.expectRevert();
        desk.withdraw(address(0), 1 ether);

        vm.expectRevert();
        desk.withdraw(address(desk), 1 ether);

        assertEq(
            address(desk).balance,
            1 ether,
            "ETH should remain permanently locked"
        );
    }

    // FINDING 2: Tokens returning no data cannot be withdrawn or sold.

    function test_PoC_noReturnTokenInventoryStuck() public {
        PoCNoReturnToken noReturn = new PoCNoReturnToken();
        PoCMockERC20 payToken = new PoCMockERC20();

        // Prefund the desk with 100 units of the no-return token.
        noReturn.mint(address(desk), 100);

        // Maker cannot withdraw the inventory.
        vm.expectRevert();
        desk.withdraw(address(noReturn), 100);

        // Configure a rate: 1 pay token per 1 no-return token.
        desk.setRate(address(payToken), address(noReturn), 1e18);

        // Fund and approve the taker.
        payToken.mint(taker, 100);

        vm.prank(taker);
        payToken.approve(address(desk), 100);

        // Payment transfer succeeds, but delivery reverts because
        // the no-return token does not return the expected bool.
        vm.prank(taker);
        vm.expectRevert();
        desk.fill(address(payToken), address(noReturn), 100);

        // The transaction is atomic: payment is rolled back.
        assertEq(payToken.balanceOf(taker), 100);

        // The no-return token inventory remains stuck.
        assertEq(noReturn.balanceOf(address(desk)), 100);
    }
}
