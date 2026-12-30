// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// Copy of a creator's token on another network for the Chainlink CCIP bridge: supply starts at 0 and is only minted
/// by the single bridge pool (BurnMintTokenPool) when tokens are locked on the home network; burned when they go back.
contract EnryBridgedToken {
    string public name;
    string public symbol;
    uint8 public immutable decimals;
    address public owner;
    address public minter;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event MinterSet(address indexed minter, bool enabled);
    event OwnershipTransferred(address indexed previous, address indexed current);

    constructor(string memory n, string memory s, uint8 d, address o) {
        name = n;
        symbol = s;
        decimals = d;
        owner = o;
        emit OwnershipTransferred(address(0), o);
    }

    function getCCIPAdmin() external view returns (address) {
        return owner;
    }

    function isMinter(address m) external view returns (bool) {
        return m != address(0) && m == minter;
    }

    /// The pool can be set once, before anything is minted. Revoking is always possible; a new pool is never allowed.
    function setMinter(address m, bool v) external {
        require(msg.sender == owner, "not owner");
        if (v) {
            require(minter == address(0) && totalSupply == 0 && m != address(0), "minter");
            minter = m;
        } else {
            require(m == minter, "minter");
            minter = address(0);
            owner = address(0); // revoking also freezes the token: no new pool can ever mint
        }
        emit MinterSet(m, v);
    }

    function mint(address to, uint256 amount) external {
        require(msg.sender == minter && minter != address(0), "not minter");
        require(to != address(0), "zero");
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }

    function burn(address from, uint256 amount) external {
        _spend(from, amount);
        _burn(from, amount);
    }

    function burnFrom(address from, uint256 amount) external {
        _spend(from, amount);
        _burn(from, amount);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        _spend(from, amount);
        _transfer(from, to, amount);
        return true;
    }

    function _spend(address from, uint256 amount) internal {
        if (from == msg.sender) return;
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            require(a >= amount, "allowance");
            allowance[from][msg.sender] = a - amount;
        }
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(to != address(0), "zero");
        require(balanceOf[from] >= amount, "balance");
        unchecked { balanceOf[from] -= amount; }
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        require(balanceOf[from] >= amount, "balance");
        unchecked {
            balanceOf[from] -= amount;
            totalSupply -= amount;
        }
        emit Transfer(from, address(0), amount);
    }
}
