document.addEventListener('DOMContentLoaded', function() {
  console.log('Test landing page loaded');
  
  // Simple interactive feature
  const button = document.createElement('button');
  button.textContent = 'Нажми меня';
  button.style.cssText = 'padding: 1rem 2rem; background: #667eea; color: white; border: none; border-radius: 4px; cursor: pointer; font-size: 1rem;';
  
  button.addEventListener('click', function() {
    alert('Агент работает! Файлы созданы успешно.');
  });
  
  document.querySelector('main').appendChild(button);
});
