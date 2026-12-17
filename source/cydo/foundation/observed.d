module cydo.foundation.observed;

struct Observed(T)
{
	@disable this(this);
	@disable void opAssign(Observed);

	private T value_;
	private void delegate() onChange_;

	this(T initial) { value_ = initial; }

	@property T value() { return value_; }
	@property const(T) value() const { return value_; }
	alias value this;

	void bind(void delegate() onChange)
	{
		assert(onChange_ is null && onChange !is null);
		onChange_ = onChange;
	}

	void opAssign(T value)
	{
		if (value_ == value)
			return;
		value_ = value;
		if (onChange_)
			onChange_();
	}
}

unittest
{
	Observed!int observed;
	static assert(!__traits(compiles, observed = Observed!int(1)));
	observed = 3;
	int changes;
	observed.bind({ ++changes; });
	observed = 3;
	assert(changes == 0);
	observed = 4;
	assert(observed.value == 4 && changes == 1);
}
