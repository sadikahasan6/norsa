<script>
	const items = Array.from({ length: 10 }, (_, i) => `Item ${i + 1}`);
</script>

<ul>
	{#each items as item}
		<li>{item}</li>
	{/each}
</ul>
